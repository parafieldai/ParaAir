// The paraair-site Worker (site.wrangler.jsonc): runs before every asset lookup ("run_worker_first": true).
// A plain-HTTP request gets a 301 to the same URL on https (path and query kept). Everything else is served from
// site/ through the ASSETS binding, which still applies html_handling and not_found_handling (404.html, status 404).
//
// Cloudflare documents that _headers rules are not applied to responses from Worker code once run_worker_first is
// set, so the Worker sets the same security headers on every asset response. SECURITY_HEADERS must match the "/*"
// block of site/_headers; scripts/check-site-worker.mjs fails when the two differ. Only the default export is
// exported: the Workers runtime treats every named export of the main module as an entrypoint.

const SECURITY_HEADERS = {
  "Strict-Transport-Security": "max-age=31536000",
  "Content-Security-Policy":
    "default-src 'self'; connect-src 'self' https://cloud.parafield.ai; img-src 'self' data:; style-src 'self'; script-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
  "X-Content-Type-Options": "nosniff",
  "Referrer-Policy": "strict-origin-when-cross-origin",
  "Permissions-Policy": "camera=(), microphone=(), geolocation=()",
};

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.protocol === "http:") {
      url.protocol = "https:";
      return new Response(null, { status: 301, headers: { Location: url.href } });
    }
    const asset = await env.ASSETS.fetch(request);
    // Responses from the binding can have immutable headers; copy before changing them.
    const response = new Response(asset.body, asset);
    for (const [name, value] of Object.entries(SECURITY_HEADERS)) {
      response.headers.set(name, value);
    }
    return response;
  },
};
