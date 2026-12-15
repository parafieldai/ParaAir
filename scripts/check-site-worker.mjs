#!/usr/bin/env node
// Runs site-worker/index.js (the paraair-site Worker) against fake requests and a stub ASSETS binding, without
// Wrangler or a deploy. Checks that plain HTTP gets a 301 to the same URL on https and never reaches the assets, that
// HTTPS requests are passed to env.ASSETS.fetch and its response comes back (status and body kept), and that every
// asset response carries exactly the headers of the "/*" block in site/_headers. Any other block in site/_headers fails
// the check, because the Worker does not apply path-specific rules. No dependencies.
//
//   node scripts/check-site-worker.mjs
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = dirname(dirname(fileURLToPath(import.meta.url)));
// Imported from a data: URL so Node treats it as an ES module without a package.json next to it.
const source = readFileSync(join(root, "site-worker", "index.js"), "utf8");
const worker = (await import("data:text/javascript," + encodeURIComponent(source))).default;

const problems = [];
function expect(condition, message) {
  if (!condition) problems.push(message);
}

/// The headers of the "/*" block in site/_headers, as [name, value] pairs. Any other block is reported as a problem:
/// with run_worker_first set, Cloudflare does not apply _headers, so only what the Worker sets reaches visitors, and
/// the Worker mirrors the "/*" block only.
function headersFile() {
  const pairs = [];
  let inAll = false;
  for (const line of readFileSync(join(root, "site", "_headers"), "utf8").split("\n")) {
    if (!line.trim() || line.trim().startsWith("#")) continue;
    if (!/^\s/.test(line)) {
      const pattern = line.trim();
      inAll = pattern === "/*";
      if (!inAll) {
        problems.push(
          `site/_headers: block "${pattern}" is not applied because the Worker runs first; put it in site-worker/index.js`,
        );
      }
      continue;
    }
    if (!inAll) continue;
    const colon = line.indexOf(":");
    pairs.push([line.slice(0, colon).trim().toLowerCase(), line.slice(colon + 1).trim()]);
  }
  return pairs;
}

/// A fake env whose ASSETS.fetch records each call and answers with `answer(request)`.
function env(answer) {
  const calls = [];
  return {
    calls,
    ASSETS: {
      async fetch(request) {
        calls.push(request);
        return answer(request);
      },
    },
  };
}

// Plain HTTP: 301 to the same URL on https, path and query kept, assets never fetched.
const redirects = [
  ["http://paraair.parafield.ai/", "https://paraair.parafield.ai/"],
  ["http://paraair.parafield.ai/pricing", "https://paraair.parafield.ai/pricing"],
  ["http://paraair.parafield.ai/appcast.xml?deploy=abc&try=2", "https://paraair.parafield.ai/appcast.xml?deploy=abc&try=2"],
  ["http://paraair.parafield.ai/help/?q=a%20b", "https://paraair.parafield.ai/help/?q=a%20b"],
];
for (const [from, to] of redirects) {
  const fake = env(() => new Response("asset"));
  const response = await worker.fetch(new Request(from), fake);
  expect(response.status === 301, `${from}: status ${response.status}, want 301`);
  expect(response.headers.get("location") === to, `${from}: Location ${response.headers.get("location")}, want ${to}`);
  expect(fake.calls.length === 0, `${from}: ASSETS.fetch was called for a plain-HTTP request`);
}

// HTTPS: passed to the binding unchanged; the binding's status and body come back with the _headers headers set.
const wanted = headersFile();
expect(wanted.length >= 5, `site/_headers: found ${wanted.length} headers in the "/*" block, expected at least 5`);
const cases = [
  ["https://paraair.parafield.ai/pricing", () => new Response("<p>pricing</p>", { status: 200 }), 200, "<p>pricing</p>"],
  // not_found_handling "404-page" answers inside the binding; the Worker must keep the 404.
  ["https://paraair.parafield.ai/no-such-page", () => new Response("<p>404</p>", { status: 404 }), 404, "<p>404</p>"],
  // html_handling redirects come from the binding too; Response.redirect() has immutable headers, like fetch().
  ["https://paraair.parafield.ai/pricing.html", () => Response.redirect("https://paraair.parafield.ai/pricing", 307), 307, ""],
];
for (const [url, answer, status, body] of cases) {
  const fake = env(answer);
  const request = new Request(url, { headers: { "If-None-Match": '"x"' } });
  let response;
  try {
    response = await worker.fetch(request, fake);
  } catch (error) {
    problems.push(`${url}: the Worker threw ${error}`);
    continue;
  }
  expect(fake.calls.length === 1, `${url}: ASSETS.fetch called ${fake.calls.length} times, want 1`);
  expect(fake.calls[0] === request, `${url}: ASSETS.fetch did not get the incoming Request`);
  expect(response.status === status, `${url}: status ${response.status}, want ${status}`);
  expect((await response.text()) === body, `${url}: body changed`);
  for (const [name, value] of wanted) {
    expect(response.headers.get(name) === value, `${url}: ${name} is ${JSON.stringify(response.headers.get(name))}, want ${JSON.stringify(value)}`);
  }
  if (status === 307) {
    expect(response.headers.get("location") === "https://paraair.parafield.ai/pricing", `${url}: the binding's Location was lost`);
  }
}

// A header the Worker sets that _headers does not have would drift silently; compare the full set both ways.
{
  const response = await worker.fetch(new Request("https://paraair.parafield.ai/"), env(() => new Response("")));
  const fromFile = new Set(wanted.map(([name]) => name));
  for (const name of response.headers.keys()) {
    if (name === "content-type") continue;
    expect(fromFile.has(name), `the Worker sets ${name}, which site/_headers "/*" does not have`);
  }
}

if (problems.length) {
  for (const problem of problems) console.error("FAIL " + problem);
  process.exit(1);
}
console.log(`site-worker: ${redirects.length} plain-HTTP redirects and ${cases.length + 1} HTTPS asset responses check out`);
