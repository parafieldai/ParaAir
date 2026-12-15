#!/usr/bin/env node
// Runs site-worker/index.js (the paraair-site Worker) against fake requests and a stub ASSETS binding, without
// Wrangler or a deploy. Checks that plain HTTP gets a 301 to the same URL on https and never reaches the assets, that
// HTTPS requests are passed to env.ASSETS.fetch and its response comes back (status and body kept), and that every
// asset response carries exactly the headers of the "/*" block in site/_headers. Any other block in site/_headers fails
// the check, because the Worker does not apply path-specific rules.
//
// The counters, with env.EVENTS stubbed by a writeDataPoint recorder: an HTML page view writes one point with the
// page, country, referring host and bot flag and nothing of the IP address, user agent or full referrer; assets,
// errors and HEAD requests write nothing; /download/<platform> answers 302 to the URL in a stubbed downloads.json
// and writes one download point; /appcast.xml from Sparkle writes the app's version; and a writeDataPoint that
// throws never changes a response. No dependencies.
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

/// A fake env whose ASSETS.fetch records each call and answers with `answer(request)`. With `events`, env.EVENTS
/// records every writeDataPoint in `points`; with events "throw", every writeDataPoint throws.
function env(answer, events) {
  const calls = [];
  const points = [];
  const fake = {
    calls,
    points,
    ASSETS: {
      async fetch(request) {
        calls.push(request);
        return answer(request);
      },
    },
  };
  if (events === "record") {
    fake.EVENTS = { writeDataPoint: (point) => void points.push(point) };
  } else if (events === "throw") {
    fake.EVENTS = {
      writeDataPoint: () => {
        throw new Error("Analytics Engine is down");
      },
    };
  }
  return fake;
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

// ---- Counters (Workers Analytics Engine, binding EVENTS) ----

const IP = "203.0.113.77";
const BROWSER = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/141.0 Safari/537.36";
const SPARKLE_AGENT = "ParaAir/0.1.0 Sparkle/2.10.0";
const STUB_DOWNLOADS = {
  mac: { tag: "v0.1.0-alpha.99", url: "https://github.com/parafieldai/ParaAir/releases/download/v0.1.0-alpha.99/ParaAir-0.1.0-alpha.99.dmg" },
  "mac-zip": { tag: "v0.1.0-alpha.99", url: "https://github.com/parafieldai/ParaAir/releases/download/v0.1.0-alpha.99/ParaAir-0.1.0-alpha.99.zip" },
  windows: { tag: "v0.1.0-alpha.98", url: "https://github.com/parafieldai/ParaAir/releases/download/v0.1.0-alpha.98/ParaAir-0.1.0-alpha.98-windows-x64.msi" },
  "windows-zip": { tag: "v0.1.0-alpha.98", url: "https://github.com/parafieldai/ParaAir/releases/download/v0.1.0-alpha.98/ParaAir-0.1.0-alpha.98-windows-x64.zip" },
};

/// A request as Cloudflare hands it to the Worker: request.cf carries the country, and the visitor's IP address
/// arrives in CF-Connecting-IP and X-Forwarded-For.
function visit(url, { agent = BROWSER, referer, country = "HK", method = "GET" } = {}) {
  const headers = { "CF-Connecting-IP": IP, "X-Forwarded-For": IP, Cookie: "should-never-be-read=1" };
  if (agent !== null) headers["User-Agent"] = agent;
  if (referer) headers.Referer = referer;
  const request = new Request(url, { method, headers });
  Object.defineProperty(request, "cf", { value: { country, asn: 4760, city: "Hong Kong", latitude: "22.3" } });
  return request;
}

/// The stub site: HTML pages, a stylesheet, a PNG, the feed, downloads.json, and 404.html for anything else.
function site(downloads = STUB_DOWNLOADS) {
  return (request) => {
    const path = new URL(request.url).pathname;
    const typed = (body, type, status = 200) => new Response(body, { status, headers: { "Content-Type": type } });
    if (path === "/downloads.json") return typed(JSON.stringify(downloads), "application/json");
    if (path === "/styles.css") return typed("body{}", "text/css; charset=utf-8");
    if (path === "/og-card.png") return typed(new Uint8Array([0x89, 0x50, 0x4e, 0x47]), "image/png");
    if (path === "/appcast.xml") return typed("<rss/>", "application/xml");
    if (["/", "/pricing", "/help/export", "/get-started"].includes(path)) return typed("<p>page</p>", "text/html; charset=utf-8");
    return typed("<p>404</p>", "text/html; charset=utf-8", 404);
  };
}

/// Runs one request through the Worker; returns the response, its body and the points written.
async function run(request, { answer = site(), events = "record" } = {}) {
  const fake = env(answer, events);
  try {
    const response = await worker.fetch(request, fake);
    return { response, body: await response.text(), points: fake.points, calls: fake.calls };
  } catch (error) {
    problems.push(`${request.method} ${request.url}: the Worker threw ${error}`);
    return { response: new Response(null, { status: 599 }), body: "", points: fake.points, calls: fake.calls };
  }
}

/// No point may carry the IP address, the user agent string, the cookie or the referrer's path and query.
function private_(label, points) {
  const text = JSON.stringify(points);
  for (const secret of [IP, BROWSER, "Macintosh", "Chrome/", "should-never-be-read", "item?id", "/item", "4760", "Hong Kong", "22.3"]) {
    expect(!text.includes(secret), `${label}: a data point contains ${JSON.stringify(secret)}: ${text}`);
  }
}

function onePoint(label, points, blobs) {
  expect(points.length === 1, `${label}: ${points.length} data points, want 1`);
  const [point] = points;
  if (!point) return;
  expect(JSON.stringify(point.blobs) === JSON.stringify(blobs), `${label}: blobs ${JSON.stringify(point.blobs)}, want ${JSON.stringify(blobs)}`);
  expect(Array.isArray(point.indexes) && point.indexes.length === 1 && point.indexes[0] === blobs[0], `${label}: indexes ${JSON.stringify(point.indexes)}, want ["${blobs[0]}"]`);
  expect(point.blobs.length <= 20 && point.blobs.every((b) => typeof b === "string"), `${label}: blobs must be at most 20 strings`);
  expect(!("doubles" in point) || point.doubles.length <= 20, `${label}: more than 20 doubles`);
}

let counterChecks = 0;
async function counter(label, request, options, check) {
  const result = await run(request, options);
  private_(label, result.points);
  await check(result);
  counterChecks += 1;
}

// Page views: one point for a 200 HTML answer to GET, with the normalized page and the external referrer's host only.
await counter("page view", visit("https://paraair.parafield.ai/pricing?utm_source=x#plans", { referer: "https://news.ycombinator.com/item?id=1" }), {}, ({ response, body, points }) => {
  expect(response.status === 200 && body === "<p>page</p>", `page view: status ${response.status} or body changed`);
  onePoint("page view", points, ["pageview", "/pricing", "HK", "news.ycombinator.com", "human", ""]);
});
await counter("home page, same-site referrer", visit("https://paraair.parafield.ai/", { referer: "https://paraair.parafield.ai/pricing" }), {}, ({ points }) => {
  onePoint("home page, same-site referrer", points, ["pageview", "/", "HK", "", "human", ""]);
});
await counter("crawler", visit("https://paraair.parafield.ai/get-started", { agent: "Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)", country: "US" }), {}, ({ points }) => {
  onePoint("crawler", points, ["pageview", "/get-started", "US", "", "bot", ""]);
});
await counter("link preview", visit("https://paraair.parafield.ai/", { agent: "Slackbot-LinkExpanding 1.0 (+https://api.slack.com/robots)" }), {}, ({ points }) => {
  expect(points[0]?.blobs[4] === "bot", `link preview: flag ${points[0]?.blobs[4]}, want bot`);
});
await counter("no user agent", visit("https://paraair.parafield.ai/help/export", { agent: null, referer: "android-app://x" }), {}, ({ points }) => {
  onePoint("no user agent", points, ["pageview", "/help/export", "HK", "", "bot", ""]);
});
// Assets, errors, redirects and HEAD requests: nothing.
for (const [label, request, status] of [
  ["stylesheet", visit("https://paraair.parafield.ai/styles.css"), 200],
  ["png", visit("https://paraair.parafield.ai/og-card.png"), 200],
  ["404 page", visit("https://paraair.parafield.ai/no-such-page"), 404],
  ["HEAD of a page", visit("https://paraair.parafield.ai/pricing", { method: "HEAD" }), 200],
  ["appcast from curl", visit("https://paraair.parafield.ai/appcast.xml?deploy=abc&try=1", { agent: "curl/8.7.1" }), 200],
  ["downloads.json", visit("https://paraair.parafield.ai/downloads.json"), 200],
]) {
  await counter(label, request, {}, ({ response, points }) => {
    expect(response.status === status, `${label}: status ${response.status}, want ${status}`);
    expect(points.length === 0, `${label}: ${points.length} data points, want none`);
  });
}

// Downloads: a 302 to the downloads.json entry, with the security headers, and one point (platform, version, country).
for (const [platform, version, country] of [["mac", "0.1.0-alpha.99", "HK"], ["mac-zip", "0.1.0-alpha.99", "GB"], ["windows", "0.1.0-alpha.98", "DE"], ["windows-zip", "0.1.0-alpha.98", ""]]) {
  const label = `/download/${platform}`;
  await counter(label, visit(`https://paraair.parafield.ai/download/${platform}`, { country, referer: "https://paraair.parafield.ai/" }), {}, ({ response, points, calls }) => {
    expect(response.status === 302, `${label}: status ${response.status}, want 302`);
    expect(response.headers.get("location") === STUB_DOWNLOADS[platform].url, `${label}: Location ${response.headers.get("location")}, want ${STUB_DOWNLOADS[platform].url}`);
    expect(response.headers.get("cache-control") === "no-store", `${label}: Cache-Control ${response.headers.get("cache-control")}, want no-store`);
    expect(response.headers.get("strict-transport-security") === "max-age=31536000", `${label}: no security headers`);
    expect(calls.length === 1 && new URL(calls[0].url).pathname === "/downloads.json", `${label}: did not read /downloads.json from ASSETS`);
    onePoint(label, points, ["download", platform, country, version, "human", ""]);
  });
}
// A target that is not a release asset of the repository is never followed: 302 to the releases page, no point.
await counter("download, foreign URL", visit("https://paraair.parafield.ai/download/mac"), { answer: site({ ...STUB_DOWNLOADS, mac: { tag: "v1.0.0", url: "https://evil.example/x.dmg" } }) }, ({ response, points }) => {
  expect(response.status === 302 && response.headers.get("location") === "https://github.com/parafieldai/ParaAir/releases", `download, foreign URL: Location ${response.headers.get("location")}`);
  expect(points.length === 0, "download, foreign URL: counted a download that did not happen");
});
await counter("download, no downloads.json", visit("https://paraair.parafield.ai/download/windows"), { answer: () => new Response("<p>404</p>", { status: 404 }) }, ({ response, points }) => {
  expect(response.status === 302 && response.headers.get("location") === "https://github.com/parafieldai/ParaAir/releases", `download, no downloads.json: status ${response.status}, Location ${response.headers.get("location")}`);
  expect(points.length === 0, "download, no downloads.json: counted a download");
});
await counter("unknown platform", visit("https://paraair.parafield.ai/download/linux"), {}, ({ response, points }) => {
  expect(response.status === 404, `unknown platform: status ${response.status}, want the 404 page`);
  expect(points.length === 0, "unknown platform: counted something");
});

// Update checks: Sparkle's user agent gives the app's version and Sparkle's; a digits-only ?build= gives the build.
await counter("update check", visit("https://paraair.parafield.ai/appcast.xml", { agent: SPARKLE_AGENT, country: "JP" }), {}, ({ response, body, points }) => {
  expect(response.status === 200 && body === "<rss/>", "update check: the feed changed");
  onePoint("update check", points, ["update_check", "0.1.0", "JP", "2.10.0", "app", ""]);
});
await counter("update check with build", visit("https://paraair.parafield.ai/appcast.xml?build=136", { agent: SPARKLE_AGENT }), {}, ({ points }) => {
  onePoint("update check with build", points, ["update_check", "0.1.0", "HK", "2.10.0", "app", "136"]);
});
await counter("update check, bad build", visit("https://paraair.parafield.ai/appcast.xml?build=abc-123", { agent: SPARKLE_AGENT }), {}, ({ points }) => {
  expect(points[0]?.blobs[5] === "", `update check, bad build: build ${points[0]?.blobs[5]}, want ""`);
});

// A writeDataPoint that throws, or no EVENTS binding at all, never changes a response.
for (const events of ["throw", undefined]) {
  const how = events ? "throwing writeDataPoint" : "no EVENTS binding";
  for (const [request, status, body] of [
    [visit("https://paraair.parafield.ai/pricing"), 200, "<p>page</p>"],
    [visit("https://paraair.parafield.ai/download/mac"), 302, ""],
    [visit("https://paraair.parafield.ai/appcast.xml", { agent: SPARKLE_AGENT }), 200, "<rss/>"],
  ]) {
    await counter(`${how}: ${request.url}`, request, { events }, ({ response, body: got }) => {
      expect(response.status === status && got === body, `${how}: ${request.url} answered ${response.status} ${JSON.stringify(got)}, want ${status}`);
      if (status === 302) expect(response.headers.get("location") === STUB_DOWNLOADS.mac.url, `${how}: the download lost its Location`);
    });
  }
}

if (problems.length) {
  for (const problem of problems) console.error("FAIL " + problem);
  process.exit(1);
}
console.log(`site-worker: ${redirects.length} plain-HTTP redirects, ${cases.length + 1} HTTPS asset responses and ${counterChecks} counter cases check out`);
