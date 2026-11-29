#!/usr/bin/env node
// Verifies site/download.js selects the right OS package (Mac .dmg vs Windows .msi),
// swaps laptop/panel images and SVG hrefs, updates document.title and aria-labels,
// and dispatches paraair-os-change events across OS detection, ?os= overrides, and clicks.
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
  const macHref = "https://github.com/parafieldai/ParaAir/releases/download/v0.1.0-alpha.15/ParaAir-0.1.0-alpha.15.dmg";
  const winHref = "https://github.com/parafieldai/ParaAir/releases/download/v0.1.0-alpha.14/ParaAir-0.1.0-alpha.14-windows-x64.msi";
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

if (failed > 0) process.exit(1);
console.log(`download check PASS: ${checks.length} OS detection cases + image/title/aria swaps + interactive switch`);
