#!/usr/bin/env node
// Prints the site's counters for the last N days (default 7): page views per day, the most viewed pages, downloads
// by platform and version, and update checks per day by app version. They come from the Workers Analytics Engine
// dataset paraair_site that site-worker/index.js writes (docs/ci-cd.md, "Site counters"), through the Analytics
// Engine SQL API. Plain Node 18+, no dependencies.
//
//   node scripts/site-metrics.mjs [days]
//
// The token: CF_ANALYTICS_TOKEN if set (a Cloudflare API token with Account > Account Analytics > Read on Parafield's
// account), else Wrangler's own sign-in (`wrangler auth token`; `wrangler login` with an account that can see
// Parafield's). It is sent only to api.cloudflare.com and never printed. CLOUDFLARE_ACCOUNT_ID defaults to the account_id in
// site.wrangler.jsonc. Data is kept for three months, so days is 1 to 90.
import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = dirname(dirname(fileURLToPath(import.meta.url)));
const DATASET = "paraair_site";

const days = Number(process.argv[2] ?? 7);
if (!Number.isInteger(days) || days < 1 || days > 90) {
  console.error("usage: node scripts/site-metrics.mjs [days]   (days: a whole number from 1 to 90; default 7)");
  process.exit(2);
}

/// Wrangler's OAuth token from `wrangler auth token` (the last line of its output), or "" when Wrangler is missing or
/// signed out. Uses the wrangler on PATH, else npx with the pinned version.
function wranglerToken() {
  for (const [command, args] of [["wrangler", ["auth", "token"]], ["npx", ["--yes", "wrangler@4.173.1", "auth", "token"]]]) {
    try {
      const out = execFileSync(command, args, { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"], timeout: 60_000 });
      const line = out.trim().split("\n").pop()?.trim() ?? "";
      if (/^[A-Za-z0-9._-]{20,}$/.test(line)) return line;
    } catch {
      // try the next way, then give up
    }
  }
  return "";
}

const token = process.env.CF_ANALYTICS_TOKEN || wranglerToken();
if (!token) {
  console.error(
    [
      "No token: CF_ANALYTICS_TOKEN is not set and `wrangler auth token` gave none (run `wrangler login`), or:",
      "Create a token at https://dash.cloudflare.com/profile/api-tokens > Create Token > Create Custom Token:",
      "  Permissions: Account | Account Analytics | Read",
      "  Account Resources: Include | Parafield's account (the account_id in site.wrangler.jsonc)",
      "Then run, without putting the token in your shell history, for example:",
      "  read -rs CF_ANALYTICS_TOKEN && export CF_ANALYTICS_TOKEN && node scripts/site-metrics.mjs",
    ].join("\n"),
  );
  process.exit(1);
}

function accountId() {
  if (process.env.CLOUDFLARE_ACCOUNT_ID) return process.env.CLOUDFLARE_ACCOUNT_ID;
  const config = readFileSync(join(root, "site.wrangler.jsonc"), "utf8");
  return config.match(/"account_id"\s*:\s*"([0-9a-f]{32})"/)?.[1] ?? "";
}
const account = accountId();
if (!/^[0-9a-f]{32}$/.test(account)) {
  console.error("Set CLOUDFLARE_ACCOUNT_ID to the 32-character account ID (site.wrangler.jsonc has none).");
  process.exit(2);
}

// The same queries as docs/ci-cd.md, "Site counters". SUM(_sample_interval) counts events even if Analytics Engine
// samples them at high volume. blob5 is "human" or "bot" for page views and downloads.
const since = `timestamp > NOW() - INTERVAL '${days}' DAY`;
const QUERIES = [
  [
    `Page views per day (last ${days} days)`,
    `SELECT formatDateTime(timestamp, '%Y-%m-%d') AS day, blob5 AS visitor, SUM(_sample_interval) AS views
     FROM ${DATASET} WHERE blob1 = 'pageview' AND ${since}
     GROUP BY day, visitor ORDER BY day, visitor`,
  ],
  [
    `Most viewed pages, people only (last ${days} days)`,
    `SELECT blob2 AS page, SUM(_sample_interval) AS views
     FROM ${DATASET} WHERE blob1 = 'pageview' AND blob5 = 'human' AND ${since}
     GROUP BY page ORDER BY views DESC LIMIT 15`,
  ],
  [
    `Downloads by platform and version (last ${days} days)`,
    `SELECT blob2 AS platform, blob4 AS version, blob5 AS visitor, SUM(_sample_interval) AS downloads
     FROM ${DATASET} WHERE blob1 = 'download' AND ${since}
     GROUP BY platform, version, visitor ORDER BY platform, version, visitor`,
  ],
  [
    `Update checks per day by app version (last ${days} days; about one a day per running Mac app)`,
    `SELECT formatDateTime(timestamp, '%Y-%m-%d') AS day, blob2 AS version, blob6 AS build, SUM(_sample_interval) AS checks
     FROM ${DATASET} WHERE blob1 = 'update_check' AND ${since}
     GROUP BY day, version, build ORDER BY day, version, build`,
  ],
];

async function query(sql) {
  const response = await fetch(`https://api.cloudflare.com/client/v4/accounts/${account}/analytics_engine/sql`, {
    method: "POST",
    headers: { Authorization: `Bearer ${token}` },
    body: `${sql.replace(/\s+/g, " ")} FORMAT JSON`,
  });
  const text = await response.text();
  if (!response.ok) {
    const hint =
      response.status === 401 || response.status === 403
        ? " (check that the token has Account Analytics Read on this account)"
        : /unknown table|does not exist/i.test(text)
          ? ` (the dataset ${DATASET} appears after the deployed Worker writes its first event)`
          : "";
    throw new Error(`SQL API answered ${response.status}${hint}: ${text.slice(0, 300).replaceAll(token, "<token>")}`);
  }
  return JSON.parse(text);
}

function table(result) {
  const columns = (result.meta ?? []).map((column) => column.name);
  const rows = (result.data ?? []).map((row) => columns.map((name) => String(row[name] ?? "")));
  if (!rows.length) return "  (none)";
  const widths = columns.map((name, i) => Math.max(name.length, ...rows.map((row) => row[i].length)));
  const numeric = columns.map((_, i) => rows.every((row) => /^-?[0-9.]+$/.test(row[i])));
  const line = (cells) => "  " + cells.map((cell, i) => (numeric[i] ? cell.padStart(widths[i]) : cell.padEnd(widths[i]))).join("  ").trimEnd();
  return [line(columns), line(widths.map((w) => "-".repeat(w))), ...rows.map(line)].join("\n");
}

let failed = false;
for (const [title, sql] of QUERIES) {
  console.log(`\n${title}`);
  try {
    console.log(table(await query(sql)));
  } catch (error) {
    failed = true;
    console.log(`  ${error.message}`);
  }
}
process.exit(failed ? 1 : 0);
