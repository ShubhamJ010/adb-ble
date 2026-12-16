#!/usr/bin/env bash
# Verify PRs add notes under CHANGELOG.md's `## [Unreleased]` section (or promote
# them into a matching release section on a release PR) instead of bumping the
# app version on every PR merge.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BASE_REF="${1:-origin/main}"

python3 - "$ROOT" "$BASE_REF" <<'PY'
import re
import subprocess
import sys
from pathlib import Path

root = Path(sys.argv[1])
base_ref = sys.argv[2]
changelog_path = root / "CHANGELOG.md"
lines = changelog_path.read_text().splitlines()

unreleased_idx = None
next_section_idx = len(lines)
for idx, line in enumerate(lines):
    if re.match(r"^##\s+\[?Unreleased\]?\s*$", line, re.IGNORECASE):
        unreleased_idx = idx
        continue
    if unreleased_idx is not None and line.startswith("## "):
        next_section_idx = idx
        break

if unreleased_idx is None:
    sys.exit("error: CHANGELOG.md is missing a '## [Unreleased]' section")

diff = subprocess.run(
    ["git", "-C", str(root), "diff", "--unified=0", f"{base_ref}...HEAD", "--", "CHANGELOG.md"],
    capture_output=True,
    text=True,
    check=True,
).stdout

if not diff.strip():
    sys.exit("error: PR must add an entry under '## [Unreleased]' in CHANGELOG.md (or apply 'skip-changelog')")

manifest = (root / "android/src/main/AndroidManifest.xml").read_text()
m_ver = re.search(r'android:versionName="([^"]+)"', manifest)
current_version = m_ver.group(1) if m_ver else ""

added_in_unreleased = False
added_release_section = False
cur_new_line = 0

for raw in diff.splitlines():
    if raw.startswith("@@"):
        m = re.search(r"\+(\d+)(?:,(\d+))?", raw)
        if m:
            cur_new_line = int(m.group(1))
        continue
    if raw.startswith("+++") or raw.startswith("---"):
        continue
    if raw.startswith("+"):
        content = raw[1:].strip()
        line_idx = cur_new_line - 1
        cur_new_line += 1
        if current_version and re.match(rf"^##\s+\[?{re.escape(current_version)}\]?(?:\s|$)", content):
            added_release_section = True
        if unreleased_idx < line_idx < next_section_idx and content and not content.startswith("## "):
            added_in_unreleased = True

if not added_in_unreleased and not added_release_section:
    sys.exit(
        "error: CHANGELOG.md diff must add entries under '## [Unreleased]' "
        "(versioned sections are created at release time)"
    )

print("changelog ok: Unreleased updated")
PY
