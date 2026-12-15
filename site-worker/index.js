// The paraair-site Worker (site.wrangler.jsonc): runs before every asset lookup ("run_worker_first": true).
// A plain-HTTP request gets a 301 to the same URL on https (path and query kept). Everything else is served from
// site/ through the ASSETS binding, which still applies html_handling and not_found_handling (404.html, status 404).
//
// Cloudflare documents that _headers rules are not applied to responses from Worker code once run_worker_first is
// set, so the Worker sets the same security headers on every asset response. SECURITY_HEADERS must match the "/*"
// block of site/_headers; scripts/check-site-worker.mjs fails when the two differ. Only the default export is
// exported: the Workers runtime treats every named export of the main module as an entrypoint.
//
// Counters (docs/ci-cd.md, "Site counters"): the Worker writes one Workers Analytics Engine data point (binding
// EVENTS, dataset paraair_site) for each
//   - page view: a GET answered 200 with text/html;
//   - download: /download/mac, /download/mac-zip, /download/windows (the MSI) and /download/windows-zip answer 302 to
//     the release asset that site/downloads.json names (written by scripts/update-site-release.py);
//   - update check: a GET of /appcast.xml from Sparkle ("ParaAir/<version> Sparkle/<version>").
// A data point holds the event kind, a page path, platform or app version, the country Cloudflare reports, and a
// referring host, release or Sparkle version. Never the IP address, the user agent string, the full referrer, a
// cookie or any other per-visitor value. Writing never delays or breaks a response: writeDataPoint returns at once
// (the runtime sends the point in the background) and every write is wrapped in try/catch.
//
//   index1, blob1  the kind: pageview, download or update_check
//   blob2          the page path (/pricing), the platform (mac, windows, ...) or the app version from the user agent
//   blob3          the country (request.cf.country, two letters; "" when Cloudflare has none)
//   blob4          the referring site's host (other sites only, else ""), the release version, or the Sparkle version
//   blob5          bot or human (from the user agent; a missing one is a bot), or app for update checks
//   blob6          update checks only: the app's build from a digits-only ?build= parameter, else ""

const SECURITY_HEADERS = {
  "Strict-Transport-Security": "max-age=31536000",
  "Content-Security-Policy":
    "default-src 'self'; connect-src 'self' https://cloud.parafield.ai; img-src 'self' data:; style-src 'self'; script-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
  "X-Content-Type-Options": "nosniff",
  "Referrer-Policy": "strict-origin-when-cross-origin",
  "Permissions-Policy": "camera=(), microphone=(), geolocation=()",
};

// /download/<platform> routes, keyed like site/downloads.json.
const DOWNLOADS = new Set(["mac", "mac-zip", "windows", "windows-zip"]);
// Only GitHub release assets of this repository are redirect targets, whatever downloads.json says.
const RELEASE_ASSET = /^https:\/\/github\.com\/parafieldai\/ParaAir\/releases\/download\/v[0-9A-Za-z.-]+\/[0-9A-Za-z._-]+$/;
const RELEASES = "https://github.com/parafieldai/ParaAir/releases";
// Crawlers, link-preview fetchers, headless browsers and command-line clients. A missing user agent counts as a bot.
const BOT = /bot|crawl|spider|slurp|preview|fetcher|facebookexternalhit|embedly|iframely|whatsapp|telegram|discord|skype|headless|lighthouse|curl|wget|python|httpclient|okhttp|go-http|axios|node-fetch|undici/i;
const SPARKLE = /^ParaAir\/(\S{1,40}) Sparkle\/(\S{1,20})/;

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.protocol === "http:") {
      url.protocol = "https:";
      return new Response(null, { status: 301, headers: { Location: url.href } });
    }
    const download = url.pathname.match(/^\/download\/([a-z-]+)\/?$/);
    if (download && DOWNLOADS.has(download[1])) {
      return withHeaders(await downloadRedirect(request, env, url, download[1]));
    }
    const asset = await env.ASSETS.fetch(request);
    // Responses from the binding can have immutable headers; copy before changing them.
    const response = withHeaders(new Response(asset.body, asset));
    if (request.method === "GET") {
      if (url.pathname === "/appcast.xml") {
        const sparkle = (request.headers.get("User-Agent") || "").match(SPARKLE);
        // Sparkle sends CFBundleShortVersionString (0.1.0 for every alpha so far), not the build. A digits-only
        // ?build= parameter, which the app adds from alpha 26 (AppUpdater's feedParameters delegate), is kept in blob6.
        const build = (url.searchParams.get("build") || "").match(/^[0-9]{1,6}$/);
        if (sparkle) record(env, "update_check", sparkle[1], request, sparkle[2], "app", build ? build[0] : "");
      } else if (response.status === 200 && (response.headers.get("Content-Type") || "").startsWith("text/html")) {
        record(env, "pageview", pagePath(url.pathname), request, referrerHost(request, url), botFlag(request));
      }
    }
    return response;
  },
};

function withHeaders(response) {
  for (const [name, value] of Object.entries(SECURITY_HEADERS)) {
    response.headers.set(name, value);
  }
  return response;
}

/// 302 to the asset site/downloads.json names for `platform`, and one download event. Without a usable entry, a 302
/// to the releases page (no event), so a download link never ends on an error.
async function downloadRedirect(request, env, url, platform) {
  let entry;
  try {
    const file = await env.ASSETS.fetch(new Request(new URL("/downloads.json", url)));
    if (file.ok) entry = (await file.json())[platform];
  } catch {
    entry = undefined;
  }
  const target = entry && typeof entry.url === "string" && RELEASE_ASSET.test(entry.url) ? entry.url : RELEASES;
  if (target !== RELEASES && request.method === "GET") {
    const version = typeof entry.tag === "string" ? entry.tag.replace(/^v/, "") : "";
    record(env, "download", platform, request, version, botFlag(request));
  }
  return new Response(null, { status: 302, headers: { Location: target, "Cache-Control": "no-store" } });
}

/// The page a path serves, without query, ".html", "/index" or a trailing slash: "/pricing", "/help/export", "/".
function pagePath(pathname) {
  let path = pathname.replace(/\.html$/, "").replace(/\/index$/, "/");
  if (path.length > 1) path = path.replace(/\/+$/, "");
  return path || "/";
}

/// The referring web site's host name, only for an http(s) referrer on another site; "" otherwise. Never the path or query.
function referrerHost(request, url) {
  try {
    const referrer = new URL(request.headers.get("Referer") || "");
    const host = referrer.hostname.toLowerCase();
    return /^https?:$/.test(referrer.protocol) && host && host !== url.hostname ? host : "";
  } catch {
    return "";
  }
}

function botFlag(request) {
  const agent = request.headers.get("User-Agent") || "";
  return !agent || BOT.test(agent) ? "bot" : "human";
}

function record(env, kind, subject, request, detail, flag, build = "") {
  try {
    if (!env.EVENTS) return;
    const country = (request.cf && request.cf.country) || "";
    env.EVENTS.writeDataPoint({
      indexes: [kind],
      blobs: [kind, subject.slice(0, 200), String(country).slice(0, 8), detail.slice(0, 100), flag, build],
    });
  } catch {
    // Counting is best effort; the response goes out regardless.
  }
}
