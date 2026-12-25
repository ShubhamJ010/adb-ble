#!/usr/bin/env bash
# Verify CHANGELOG.md follows the Kami changelog format kept in
# docs/CHANGELOG_TEMPLATE.md. Normal trees are checked under
# `## [Unreleased]`; on a release commit where `[Unreleased]` is empty, the
# latest versioned section is checked instead.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

python3 - "$ROOT/CHANGELOG.md" <<'PY'
import re
import sys
from pathlib import Path

path = Path(sys.argv[1])
lines = path.read_text().splitlines()

headings = [(idx, line[3:].strip()) for idx, line in enumerate(lines) if line.startswith("## ")]
unreleased = next(
    (idx for idx, title in headings if re.match(r"^\[?Unreleased\]?$", title, re.IGNORECASE)),
    None,
)
if unreleased is None:
    sys.exit("error: CHANGELOG.md is missing a '## [Unreleased]' section")


def block_after(index):
    end = len(lines)
    for idx in range(index + 1, len(lines)):
        if lines[idx].startswith("## "):
            end = idx
            break
    return lines[index + 1:end]


def has_content(block):
    return any(line.strip() for line in block)


block = block_after(unreleased)
label = "## [Unreleased]"
if not has_content(block):
    latest = next(
        ((idx, title) for idx, title in headings if idx > unreleased and title.lower() != "unreleased"),
        None,
    )
    if latest is None:
        sys.exit("error: '## [Unreleased]' is empty and no versioned section follows")
    label = f"## {latest[1]}"
    block = block_after(latest[0])
    if not has_content(block):
        sys.exit(f"error: '{label}' has no Breaking changes, Features, or Fixes entries")

allowed = {"breaking changes": "Breaking changes", "features": "Features", "fixes": "Fixes"}
sections = []
current = None
entry = None


def finish_entry():
    global entry
    if entry is None:
        return
    text = " ".join(entry["lines"]).strip()
    m = re.match(r"^\*\*([^*]+)\*\*:\s*(.+)$", text)
    if not m:
        sys.exit(
            f"error: {entry['section']} entry {entry['num']} must start with "
            "'**Lead**: detail'"
        )
    lead, detail = m.group(1).strip(), m.group(2).strip()
    if not (2 <= len(lead) <= 60):
        sys.exit(f"error: {entry['section']} entry {entry['num']} lead must be 2-60 characters")
    if len(detail) < 6:
        sys.exit(f"error: {entry['section']} entry {entry['num']} needs a clear detail")
    if len(text) > 200:
        sys.exit(f"error: {entry['section']} entry {entry['num']} is {len(text)} chars; limit is 200")
    if "\u2014" in text or "\u2013" in text:
        sys.exit(f"error: {entry['section']} entry {entry['num']} uses an em or en dash")
    entry = None


for raw in block:
    line = raw.rstrip()
    if not line.strip():
        finish_entry()
        continue
    if line.startswith("### "):
        finish_entry()
        title = line[4:].strip()
        key = title.lower()
        if key not in allowed:
            sys.exit(
                f"error: unknown changelog section '### {title}'. Use Breaking changes, Features, or Fixes"
            )
        if any(s["key"] == key for s in sections):
            sys.exit(f"error: duplicate changelog section '### {title}'")
        current = {"key": key, "title": allowed[key], "entries": []}
        sections.append(current)
        continue
    if current is None:
        sys.exit(f"error: content under '{label}' must sit under a ### section heading")

    number = re.match(r"^(\d+)\.\s+(.+)$", line)
    if number:
        finish_entry()
        num = int(number.group(1))
        if num != len(current["entries"]) + 1:
            sys.exit(
                f"error: {current['title']} entries must be numbered 1..N in order "
                f"(found {num}, expected {len(current['entries']) + 1})"
            )
        entry = {"section": current["title"], "num": num, "lines": [number.group(2)]}
        current["entries"].append(entry)
        continue
    if line.startswith("- ") or line.startswith("* "):
        sys.exit(f"error: {current['title']} entries must use numbered '1.' lists")
    if entry is not None and line.startswith((" ", "\t")):
        entry["lines"].append(line.strip())
        continue
    finish_entry()
    sys.exit(f"error: unexpected line under {current['title']}: {line.strip()[:80]}")

finish_entry()

if not sections:
    sys.exit(f"error: '{label}' has no Breaking changes, Features, or Fixes entries")
for section in sections:
    if not section["entries"]:
        sys.exit(f"error: '### {section['title']}' has no entries. Drop the empty section")

total = sum(len(s["entries"]) for s in sections)
if not (1 <= total <= 8):
    sys.exit(f"error: '{label}' has {total} entries; keep 1-8 by grouping related work")

order = [s["key"] for s in sections]
expected = [k for k in ("breaking changes", "features", "fixes") if k in order]
if order != expected:
    sys.exit("error: section order must be Breaking changes, Features, Fixes")

print(f"changelog format ok: {total} entries across {len(sections)} sections ({label})")
PY
