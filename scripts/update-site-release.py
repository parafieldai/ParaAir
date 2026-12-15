#!/usr/bin/env python3
"""Point the site's download buttons at one GitHub release.

The download links on the pages go to the site Worker's routes (/download/mac, /download/windows,
/download/windows-zip; /download/mac-zip has no link), which answer 302 to the release asset named in
site/downloads.json and count the download (site-worker/index.js). This script writes that file: with --tag the
"mac" (.dmg) and "mac-zip" (the Sparkle .zip) entries, with --windows-tag the "windows" (MSI) and "windows-zip"
entries; entries for the other platform are kept as they are.

It also rewrites, in every page that offers the download (site/index.html, site/pricing.html and
site/get-started.html by default), every element marked data-release-download (href /download/mac),
data-release-notes (href), data-release-label (text) and data-release-size (text). With --windows-tag it also
rewrites the Windows links: data-win-download on each download button (/download/windows, the MSI installer),
data-win-zip (href /download/windows-zip, the portable ZIP), data-win-notes (href) and data-win-label (text). The
pages stay static: no script is needed to see the version or download it. Every page is checked before any file
is written, and running it twice with the same release changes nothing the second time.

    python3 scripts/update-site-release.py --tag v0.1.0-alpha.2 --asset dist/ParaAir-0.1.0-alpha.2.dmg
    python3 scripts/update-site-release.py --tag v0.1.0-alpha.21 --asset dist/ParaAir-0.1.0-alpha.21.dmg \\
        --windows-tag v0.1.0-alpha.21
"""

import argparse
import json
import re
import sys
from pathlib import Path

REPO = "https://github.com/parafieldai/ParaAir"
SITE = Path(__file__).resolve().parent.parent / "site"
PAGES = ("index.html", "pricing.html", "get-started.html")
DOWNLOADS = SITE / "downloads.json"
# The Worker routes the pages link to; each answers 302 to its entry in downloads.json.
ROUTE = {"mac": "/download/mac", "mac-zip": "/download/mac-zip", "windows": "/download/windows",
         "windows-zip": "/download/windows-zip"}
TAG = re.compile(r"^v(\d+)\.(\d+)\.(\d+)(?:-(win-)?(alpha|beta|rc)\.(\d+))?$")


def label(tag: str) -> str:
    """v0.1.0-alpha.2 -> 0.1.0 alpha 2, v0.1.0-win-alpha.1 -> 0.1.0 win alpha 1."""
    m = TAG.match(tag)
    if not m:
        sys.exit(f"tag must look like v1.2.3, v1.2.3-alpha.4, or v1.2.3-win-alpha.1, got {tag!r}")
    text = ".".join(m.group(1, 2, 3))
    if m.group(5):
        prefix = "win " if m.group(4) else ""
        text += f" {prefix}{m.group(5)} {m.group(6)}"
    return text.replace(" ", "&nbsp;")


def size(path: Path) -> str:
    megabytes = path.stat().st_size / 1_000_000
    return f"{megabytes:.0f}&nbsp;MB" if megabytes >= 10 else f"{megabytes:.1f}&nbsp;MB"


def set_attr(html: str, marker: str, attr: str, value: str) -> tuple[str, int]:
    pattern = re.compile(rf'(<[a-z]+\b[^>]*\b{marker}\b[^>]*\b{attr}=")[^"]*(")')
    return pattern.subn(lambda m: m.group(1) + value + m.group(2), html)


def set_text(html: str, marker: str, value: str) -> tuple[str, int]:
    pattern = re.compile(rf'(<([a-z]+)\b[^>]*\b{marker}\b[^>]*>)[^<]*(</\2>)')
    return pattern.subn(lambda m: m.group(1) + value + m.group(3), html)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--tag", help="macOS release tag (e.g. v0.1.0-alpha.14)")
    parser.add_argument("--asset", "--zip", dest="asset", type=Path,
                        help="the macOS file the buttons download (the notarized .dmg)")
    parser.add_argument("--mac-zip", help="macOS ZIP filename on the release (default: the --asset name with .zip)")
    parser.add_argument("--windows-tag", help="Windows release tag (e.g. v0.1.0-win-alpha.1)")
    parser.add_argument("--windows-msi", help="Windows MSI filename on the release")
    parser.add_argument("--windows-zip", help="Windows portable ZIP filename on the release")
    parser.add_argument("--page", dest="pages", action="append", type=Path,
                        help="a page to update; repeat for several (default: %s in site/)" % " and ".join(PAGES))
    parser.add_argument("--downloads", type=Path, default=DOWNLOADS,
                        help="the redirect targets the Worker reads (default: site/downloads.json)")
    args = parser.parse_args()
    if not args.tag and not args.windows_tag:
        sys.exit("provide --tag/--asset (Mac) and/or --windows-tag (Windows)")
    if args.tag and (not args.asset or not args.asset.is_file()):
        sys.exit(f"no such file: {args.asset}")
    pages = args.pages or [SITE / name for name in PAGES]
    downloads = json.loads(args.downloads.read_text(encoding="utf-8")) if args.downloads.is_file() else {}
    if args.tag:
        label(args.tag)  # exits on a malformed tag before anything is written
        mac_zip = args.mac_zip or args.asset.with_suffix(".zip").name
        downloads["mac"] = {"tag": args.tag, "url": f"{REPO}/releases/download/{args.tag}/{args.asset.name}"}
        downloads["mac-zip"] = {"tag": args.tag, "url": f"{REPO}/releases/download/{args.tag}/{mac_zip}"}
    if args.windows_tag:
        label(args.windows_tag)
        version = args.windows_tag[1:] if args.windows_tag.startswith("v") else args.windows_tag
        msi_name = args.windows_msi or f"ParaAir-{version}-windows-x64.msi"
        zip_name = args.windows_zip or f"ParaAir-{version}-windows-x64.zip"
        downloads["windows"] = {"tag": args.windows_tag, "url": f"{REPO}/releases/download/{args.windows_tag}/{msi_name}"}
        downloads["windows-zip"] = {"tag": args.windows_tag,
                                    "url": f"{REPO}/releases/download/{args.windows_tag}/{zip_name}"}
    updated = []
    for page in pages:
        html = page.read_text(encoding="utf-8")
        mac_count = win_count = 0
        if args.tag:
            notes = f"{REPO}/releases/tag/{args.tag}"
            release_label, release_size = label(args.tag), size(args.asset)
            html, buttons = set_attr(html, "data-release-download", "href", ROUTE["mac"])
            html, note_links = set_attr(html, "data-release-notes", "href", notes)
            html, labels = set_text(html, "data-release-label", release_label)
            html, sizes = set_text(html, "data-release-size", release_size)
            if not (buttons and note_links and labels and sizes):
                sys.exit(f"{page} is missing a data-release-download, -notes, -label or -size element; nothing was written")
            mac_count = buttons
        if args.windows_tag:
            win_msi, win_zip = ROUTE["windows"], ROUTE["windows-zip"]
            win_notes = f"{REPO}/releases/tag/{args.windows_tag}"
            win_label = label(args.windows_tag)
            html, win_downloads = set_attr(html, "data-release-download", "data-win-download", win_msi)
            html, win_zips = set_attr(html, "data-win-zip", "href", win_zip)
            html, win_note_links = set_attr(html, "data-win-notes", "href", win_notes)
            html, win_labels = set_text(html, "data-win-label", win_label)
            if not (win_downloads and win_zips and win_note_links and win_labels):
                sys.exit(f"{page} is missing a Windows release marker; nothing was written")
            win_count = win_downloads
        updated.append((page, html, mac_count, win_count))
    for page, html, _, _ in updated:
        page.write_text(html, encoding="utf-8")
    args.downloads.write_text(json.dumps(downloads, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    tags = " + ".join(t for t in (args.tag, args.windows_tag) if t)
    # Each download button carries the Mac link in href and the Windows link in data-win-download, so the
    # two counts are reported side by side instead of added together.
    def page_counts(mac_count: int, win_count: int) -> str:
        parts = [f"{mac_count} Mac"] if args.tag else []
        parts += [f"{win_count} Windows"] if args.windows_tag else []
        return ", ".join(parts)
    links = "; ".join(f"{page.name}: {page_counts(mac, win)}" for page, _, mac, win in updated)
    print(f"site now offers {tags} (download links in {links}; redirect targets in {args.downloads.name})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
