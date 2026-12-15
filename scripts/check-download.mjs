#!/usr/bin/env node
// Verifies site/download.js selects the right OS package (Mac .dmg vs Windows .msi),
// swaps laptop/panel images and SVG hrefs, updates document.title and aria-labels,
// and dispatches paraair-os-change events across OS detection, ?os= overrides, and clicks.
// Also reads site/index.html, pricing.html and get-started.html: each button links /download/mac and has
// data-win-download="/download/windows", the portable ZIP link is /download/windows-zip (the Worker answers each with a
// 302 to its entry in site/downloads.json and counts it), the version labels match the releases downloads.json names,
// and a Windows-only note links to /code-signing. downloads.json itself must name a release asset for each platform.
//
//   node scripts/check-download.mjs [path/to/download.js]
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import vm from "node:vm";

const root = dirname(dirname(fileURLToPath(import.meta.url)));
const source = readFileSync(process.argv[2] ?? join(root, "site", "download.js"), "utf8");

function makeAttrElement(initialAttrs, dataset = {}) {
  const attrs = { ...initialAttrs };
  return {
    dataset: { ...dataset },
    getAttribute: (name) => (name in attrs ? attrs[name] : null),
    setAttribute: (name, value) => { attrs[name] = value; },
    attrs,
  };
}

function makePage() {
  const macHref = "/download/mac";
  const winHref = "/download/windows";
  const label = { textContent: "Download for Mac" };
  const button = makeAttrElement({ href: macHref }, { winDownload: winHref });
  button.querySelector = (sel) => (sel === "[data-release-button-label]" ? label : null);

  const macBlock = { dataset: { os: "mac" }, hidden: false };
  const winBlock = { dataset: { os: "windows" }, hidden: true };

  const laptopImg = makeAttrElement(
    { src: "media/macbook-pro.webp", alt: "MacBook Pro" },
    { macSrc: "media/macbook-pro.webp", winSrc: "media/windows-laptop.webp", macAlt: "MacBook Pro", winAlt: "Windows laptop" },
  );
  const storySvgImg = makeAttrElement(
    { href: "media/macbook-pro.webp" },
    { macHref: "media/macbook-pro.webp", winHref: "media/windows-laptop.webp" },
  );
  const storyAria = makeAttrElement(
    { "aria-label": "Your Mac plays the video" },
    { macAria: "Your Mac plays the video", winAria: "Your PC plays the video" },
  );

  const listeners = new Map();
  const makeSwitch = (target) => ({
    dataset: { osSwitch: target },
    addEventListener: (event, fn) => listeners.set(`${target}:${event}`, fn),
  });
  const toWin = makeSwitch("windows");
  const toMac = makeSwitch("mac");

  const documentElement = {
    dataset: {
      macTitle: "ParaAir: cloud storage as a Mac drive",
      winTitle: "ParaAir: cloud storage as a Windows drive",
    },
  };
  const doc = {
    title: "ParaAir: cloud storage as a Mac drive",
    documentElement,
    querySelectorAll: (selector) => {
      if (selector === "[data-release-download]") return [button];
      if (selector === "[data-os]") return [macBlock, winBlock];
      if (selector === "[data-os-src]") return [laptopImg];
      if (selector === "[data-os-href]") return [storySvgImg];
      if (selector === "[data-os-aria]") return [storyAria];
      if (selector === "[data-os-switch]") return [toWin, toMac];
      return [];
    },
  };
  const events = [];

  return {
    macHref,
    winHref,
    label,
    macBlock,
    winBlock,
    laptopImg,
    storySvgImg,
    storyAria,
    doc,
    events,
    getHref: () => button.attrs.href,
    clickSwitch: (target) => listeners.get(`${target}:click`)?.(),
  };
}

function run(env) {
  const page = makePage();
  class FakeCustomEvent {
    constructor(type, init) {
      this.type = type;
      this.detail = init?.detail;
    }
  }
  const window = {
    navigator: env.navigator ?? {},
    location: { search: env.search ?? "" },
    dispatchEvent: (ev) => page.events.push(ev),
  };
  vm.runInNewContext(source, { document: page.doc, window, URLSearchParams, CustomEvent: FakeCustomEvent });
  return page;
}

const checks = [
  { name: "Windows via userAgentData", env: { navigator: { userAgentData: { platform: "Windows" } } }, wantOS: "windows" },
  { name: "Windows via platform Win32", env: { navigator: { platform: "Win32", userAgent: "Mozilla/5.0 (Windows NT 10.0; Win64; x64)" } }, wantOS: "windows" },
  { name: "macOS via userAgentData", env: { navigator: { userAgentData: { platform: "macOS" } } }, wantOS: "mac" },
  { name: "macOS via MacIntel", env: { navigator: { platform: "MacIntel", userAgent: "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)" } }, wantOS: "mac" },
  { name: "URL ?os=windows overrides Mac browser", env: { navigator: { platform: "MacIntel" }, search: "?os=windows" }, wantOS: "windows" },
  { name: "URL ?os=mac overrides Windows browser", env: { navigator: { platform: "Win32" }, search: "?os=mac" }, wantOS: "mac" },
];

let failed = 0;
function assertState(label, page, wantOS) {
  const isWin = wantOS === "windows";
  const wantHref = isWin ? page.winHref : page.macHref;
  const wantText = isWin ? "Download for Windows" : "Download for Mac";
  const wantImg = isWin ? "media/windows-laptop.webp" : "media/macbook-pro.webp";
  const wantTitle = isWin ? "ParaAir: cloud storage as a Windows drive" : "ParaAir: cloud storage as a Mac drive";
  const wantAria = isWin ? "Your PC plays the video" : "Your Mac plays the video";
  const ok = page.getHref() === wantHref
    && page.label.textContent === wantText
    && (!page.macBlock.hidden) === !isWin
    && (!page.winBlock.hidden) === isWin
    && page.laptopImg.attrs.src === wantImg
    && page.storySvgImg.attrs.href === wantImg
    && page.storyAria.attrs["aria-label"] === wantAria
    && page.doc.title === wantTitle
    && page.doc.documentElement.dataset.os === wantOS
    && page.events[page.events.length - 1]?.detail?.os === wantOS;
  if (!ok) {
    failed += 1;
    console.error(`download check FAIL [${label}]:`, {
      href: page.getHref(),
      text: page.label.textContent,
      img: page.laptopImg.attrs.src,
      svgHref: page.storySvgImg.attrs.href,
      title: page.doc.title,
      os: page.doc.documentElement.dataset.os,
    });
  }
}

for (const c of checks) {
  const page = run(c.env);
  assertState(c.name, page, c.wantOS);
}

const interactive = run({ navigator: { platform: "MacIntel" } });
assertState("interactive initial mac", interactive, "mac");
interactive.clickSwitch("windows");
assertState("interactive switched to windows", interactive, "windows");
interactive.clickSwitch("mac");
assertState("interactive switched back to mac", interactive, "mac");

// The redirect targets: site/downloads.json names, for each /download/<platform> route, a release tag and that
// release's asset (scripts/update-site-release.py writes it; check-site.py checks the same).
const RELEASE = "https://github.com/parafieldai/ParaAir/releases/download/";
const ASSETS = {
  mac: (v) => `ParaAir-${v}.dmg`,
  "mac-zip": (v) => `ParaAir-${v}.zip`,
  windows: (v) => `ParaAir-${v}-windows-x64.msi`,
  "windows-zip": (v) => `ParaAir-${v}-windows-x64.zip`,
};
const TAG = /^v\d+\.\d+\.\d+(?:-(?:win-)?(?:alpha|beta|rc)\.\d+)?$/;
let pageChecks = 0;
function pageFail(page, message) {
  failed += 1;
  console.error(`download check FAIL [${page}]: ${message}`);
}
let downloads = {};
try {
  downloads = JSON.parse(readFileSync(join(root, "site", "downloads.json"), "utf8"));
} catch (error) {
  pageFail("downloads.json", `not readable JSON: ${error.message}`);
}
for (const [platform, asset] of Object.entries(ASSETS)) {
  const entry = downloads[platform];
  if (!entry || !TAG.test(entry.tag ?? "")) {
    pageFail("downloads.json", `${platform}: no release tag (${JSON.stringify(entry?.tag)})`);
    continue;
  }
  const want = `${RELEASE}${entry.tag}/${asset(entry.tag.slice(1))}`;
  if (entry.url !== want) pageFail("downloads.json", `${platform}: url ${entry.url}, want ${want}`);
}
if (downloads.windows?.tag !== downloads["windows-zip"]?.tag) {
  pageFail("downloads.json", "the MSI and the portable ZIP come from different releases");
}
// "v0.1.0-alpha.23" as the pages label it: "0.1.0&nbsp;alpha&nbsp;23" (scripts/update-site-release.py, label()).
function label(tag) {
  const m = (tag ?? "").match(/^v(\d+\.\d+\.\d+)(?:-(win-)?(alpha|beta|rc)\.(\d+))?$/);
  if (!m) return null;
  return (m[3] ? `${m[1]} ${m[2] ? "win " : ""}${m[3]} ${m[4]}` : m[1]).replaceAll(" ", "&nbsp;");
}

// The pages themselves: every download button links /download/mac by default and /download/windows (the MSI
// installer) as data-win-download, so it works without JavaScript; the portable ZIP stays a secondary link; the
// version labels name the releases in downloads.json; and the Windows copy near the download says the build isn't
// code signed yet (with a link to /code-signing).
const PAGES = ["index.html", "pricing.html", "get-started.html"];
for (const page of PAGES) {
  const html = readFileSync(join(root, "site", page), "utf8");
  if (html.includes(RELEASE)) pageFail(page, "links a release asset directly; use the /download/ routes");
  const buttons = html.match(/<a\b[^>]*\bdata-release-download\b[^>]*>/g) ?? [];
  if (!buttons.length) pageFail(page, "no data-release-download button");
  for (const tag of buttons) {
    const href = tag.match(/\bhref="([^"]*)"/)?.[1] ?? "";
    const win = tag.match(/\bdata-win-download="([^"]*)"/)?.[1] ?? "";
    if (href !== "/download/mac") pageFail(page, `button href is ${href}, want /download/mac`);
    if (win !== "/download/windows") pageFail(page, `data-win-download is ${win}, want /download/windows`);
  }
  const zips = [...html.matchAll(/<a\b[^>]*\bdata-win-zip\b[^>]*\bhref="([^"]*)"/g)].map((z) => z[1]);
  if (!zips.length) pageFail(page, "no data-win-zip link to the portable ZIP");
  for (const zip of zips) {
    if (zip !== "/download/windows-zip") pageFail(page, `data-win-zip href is ${zip}, want /download/windows-zip`);
  }
  for (const [marker, platform] of [["data-release-label", "mac"], ["data-win-label", "windows"]]) {
    const want = label(downloads[platform]?.tag);
    const found = [...html.matchAll(new RegExp(`<([a-z]+)\\b[^>]*\\b${marker}\\b[^>]*>([^<]*)</\\1>`, "g"))].map((x) => x[2]);
    if (!found.length) pageFail(page, `no ${marker} element`);
    for (const text of found) {
      if (text !== want) pageFail(page, `${marker} says ${text}, but downloads.json offers ${downloads[platform]?.tag}`);
    }
  }
  const signingNote = /<p\b[^>]*\bdata-os="windows"[^>]*>[^]*?<\/p>/g;
  const notes = [...html.matchAll(signingNote)].filter((p) => /SmartScreen/.test(p[0]) && /href="\/code-signing"/.test(p[0]));
  if (!notes.length) pageFail(page, "no Windows-only note about SmartScreen that links to /code-signing");
  pageChecks += 1;
}

if (failed > 0) process.exit(1);
console.log(`download check PASS: ${checks.length} OS detection cases + image/title/aria swaps + interactive switch + downloads.json + ${pageChecks} pages (/download/ links, labels, signing note)`);
