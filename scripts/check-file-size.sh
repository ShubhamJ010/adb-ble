#!/usr/bin/env bash
# Enforce source file line limits across the project.
# Every Swift/Java source file must stay at or below MAX_LINES; there are no
# legacy overrides. Split files instead of raising the limit.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

MAX_LINES=600
FAILED=0

while IFS= read -r file; do
  lines="$(wc -l < "$file" | tr -d '[:space:]')"
  if (( lines > MAX_LINES )); then
    printf 'error: %s is %d lines (max %d). Split it.\n' "$file" "$lines" "$MAX_LINES" >&2
    FAILED=1
  fi
done < <(
  find \
    mac/Sources \
    mac/Tests \
    mac/APKQuickLook \
    mac/ShareExtension \
    mac/LiveActivityExtension \
    android/src/main/java \
    android/src/test/java \
    -type f \( -name '*.swift' -o -name '*.java' \) | sort
)

if (( FAILED )); then
  exit 1
fi

echo "file size ok (max $MAX_LINES lines)"
