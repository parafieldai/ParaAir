#!/usr/bin/env python3
"""Turn a GitHub release's notes (markdown) into the HTML notes of the update window.

    gh release view v0.1.0-alpha.21 --json body --jq .body | python3 -I scripts/release-notes-html.py > notes.html

ParaAir's release notes list the changes under a line such as "**New in alpha 21**". When that line is there, only
its list becomes the update window's notes; the rest (installing, Windows, checksums) is for the release page.
Without it, every paragraph and list before the checksums is used. Only bullet lists, **bold**, `code` and
[links](https://...) are kept; everything else is escaped text. The output feeds scripts/make-appcast.py --notes.
"""
import html
import re
import sys

NEW_IN = re.compile(r"^\*\*New in\b.*\*\*:?$", re.I)
STOP = re.compile(r"^(```|(\*\*)?SHA-256(\*\*)?:?$)", re.I)
BULLET = re.compile(r"^\s*[-*]\s+(.*)$")


def inline(text):
    # Code spans first, kept aside so nothing inside them is read as markdown; bold may span them.
    codes = []

    def keep(match):
        codes.append("<code>" + html.escape(match.group(1), quote=False) + "</code>")
        return f"\0{len(codes) - 1}\0"

    text = html.escape(re.sub(r"`([^`]+)`", keep, text), quote=False)
    text = re.sub(r"\*\*(.+?)\*\*", r"<strong>\1</strong>", text)
    text = re.sub(r"\[([^\]]+)\]\((https://[^)\s]+)\)",
                  lambda m: '<a href="' + m.group(2).replace('"', "%22") + '">' + m.group(1) + "</a>", text)
    return re.sub(r"\0(\d+)\0", lambda m: codes[int(m.group(1))], text)


def blocks(lines):
    """Paragraphs and bullet lists, as HTML lines."""
    out, paragraph, items = [], [], []

    def flush():
        if paragraph:
            out.append("<p>" + inline(" ".join(paragraph)) + "</p>")
            paragraph.clear()
        if items:
            out.extend(["<ul>", *("<li>" + inline(item) + "</li>" for item in items), "</ul>"])
            items.clear()

    for line in lines:
        bullet = BULLET.match(line)
        if not line.strip():
            flush()
        elif bullet:
            if paragraph:
                flush()
            items.append(bullet.group(1).strip())
        elif items and line[:1] in (" ", "\t"):
            items[-1] += " " + line.strip()
        else:
            if items:
                flush()
            paragraph.append(line.strip())
    flush()
    return out


def notes(markdown):
    lines = markdown.replace("\r\n", "\n").replace("\r", "\n").split("\n")
    stop = next((i for i, line in enumerate(lines) if STOP.match(line.strip())), len(lines))
    lines = lines[:stop]
    start = next((i for i, line in enumerate(lines) if NEW_IN.match(line.strip())), None)
    if start is not None:
        section = []
        for line in lines[start + 1:]:
            if not line.strip():
                if section:
                    break
                continue
            if not BULLET.match(line) and not (section and line[:1] in (" ", "\t")):
                break
            section.append(line)
        if section:
            lines = section
    return blocks(lines)


def main():
    result = notes(sys.stdin.read())
    if not result:
        sys.exit("the release has no notes")
    print("\n".join(result))


if __name__ == "__main__":
    main()
