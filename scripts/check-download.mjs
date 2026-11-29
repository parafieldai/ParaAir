#!/usr/bin/env node
// Verifies site/download.js selects the right OS package (Mac .dmg vs Windows .msi)
// from userAgentData, platform/userAgent, ?os= overrides, and manual OS switch clicks.
//
//   node scripts/check-download.mjs [path/to/download.js]
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import vm from "node:vm";

const root = dirname(dirname(fileURLToPath(import.meta.url)));
const source = readFileSync(process.argv[2] ?? join(root, "site", "download.js"), "utf8");

function makePage() {
  const macHref = "https://github.com/parafieldai/ParaAir/releases/download/v0.1.0-alpha.14/ParaAir-0.1.0-alpha.14.dmg";
  const winHref = "https://github.com/parafieldai/ParaAir/releases/download/v0.1.0-win-alpha.1/ParaAir-0.1.0-win-alpha.1-windows-x64.msi";
  const label = { textContent: "Download for Mac" };
  let currentHref = macHref;
  const button = {
    dataset: { winDownload: winHref },
    getAttribute: (name) => (name === "href" ? currentHref : null),
    setAttribute: (name, value) => { if (name === "href") currentHref = value; },
    querySelector: (sel) => (sel === "[data-release-button-label]" ? label : null),
  };
  const macBlock = { dataset: { os: "mac" }, hidden: false };
  const winBlock = { dataset: { os: "windows" }, hidden: true };
  const listeners = new Map();
  const makeSwitch = (target) => ({
    dataset: { osSwitch: target },
    addEventListener: (event, fn) => listeners.set(`${target}:${event}`, fn),
  });
  const toWin = makeSwitch("windows");
  const toMac = makeSwitch("mac");

  return {
    macHref,
    winHref,
    label,
    macBlock,
    winBlock,
    getHref: () => currentHref,
    clickSwitch: (target) => listeners.get(`${target}:click`)?.(),
    document: {
      querySelectorAll: (selector) => {
        if (selector === "[data-release-download]") return [button];
        if (selector === "[data-os]") return [macBlock, winBlock];
        if (selector === "[data-os-switch]") return [toWin, toMac];
        return [];
      },
    },
  };
}

function run(env) {
  const page = makePage();
  const window = {
    navigator: env.navigator ?? {},
    location: { search: env.search ?? "" },
  };
  vm.runInNewContext(source, { document: page.document, window, URLSearchParams });
  return page;
}

const checks = [
  {
    name: "Windows via userAgentData",
    env: { navigator: { userAgentData: { platform: "Windows" } } },
    wantOS: "windows",
  },
  {
    name: "Windows via platform Win32",
    env: { navigator: { platform: "Win32", userAgent: "Mozilla/5.0 (Windows NT 10.0; Win64; x64)" } },
    wantOS: "windows",
  },
  {
    name: "macOS via userAgentData",
    env: { navigator: { userAgentData: { platform: "macOS" } } },
    wantOS: "mac",
  },
  {
    name: "macOS via MacIntel",
    env: { navigator: { platform: "MacIntel", userAgent: "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)" } },
    wantOS: "mac",
  },
  {
    name: "URL ?os=windows overrides Mac browser",
    env: { navigator: { platform: "MacIntel" }, search: "?os=windows" },
    wantOS: "windows",
  },
  {
    name: "URL ?os=mac overrides Windows browser",
    env: { navigator: { platform: "Win32" }, search: "?os=mac" },
    wantOS: "mac",
  },
];

let failed = 0;
function assertState(label, page, wantOS) {
  const wantHref = wantOS === "windows" ? page.winHref : page.macHref;
  const wantText = wantOS === "windows" ? "Download for Windows" : "Download for Mac";
  const wantMacShown = wantOS === "mac";
  const wantWinShown = wantOS === "windows";
  const ok = page.getHref() === wantHref
    && page.label.textContent === wantText
    && (!page.macBlock.hidden) === wantMacShown
    && (!page.winBlock.hidden) === wantWinShown;
  if (!ok) {
    failed += 1;
    console.error(`download check FAIL [${label}]: href=${page.getHref()} text=${page.label.textContent} macShown=${!page.macBlock.hidden} winShown=${!page.winBlock.hidden}`);
  }
}

for (const c of checks) {
  const page = run(c.env);
  assertState(c.name, page, c.wantOS);
}

// Verify interactive OS switch toggles both directions cleanly.
const interactive = run({ navigator: { platform: "MacIntel" } });
assertState("interactive initial mac", interactive, "mac");
interactive.clickSwitch("windows");
assertState("interactive switched to windows", interactive, "windows");
interactive.clickSwitch("mac");
assertState("interactive switched back to mac", interactive, "mac");

if (failed > 0) process.exit(1);
console.log(`download check PASS: ${checks.length} OS detection cases + interactive switch`);
