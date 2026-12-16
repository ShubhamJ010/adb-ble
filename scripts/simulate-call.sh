#!/usr/bin/env bash
# Manual call-UI stub (debug builds only): relaunch AdbBle with
# --simulate-call, capture menu bar. Requires a DEBUG build installed at
# /Applications/AdbBle.app (release builds compile the stub out).
# Retries up to 3 launches: ActivityKit foreground activation is flaky when
# another app is frontmost, and a refused request sticks for that process.
# Usage: scripts/simulate-call.sh ringing|active [out.png]
set -euo pipefail
STATE="${1:-active}"
OUT="${2:-/tmp/adbble-call-$STATE.png}"

found() {
  python3 - "$1" <<'PY'
import sys
from PIL import Image
img = Image.open(sys.argv[1]).convert("RGB")
w, h = img.size
green = sum(1 for y in range(0, min(h, 120)) for x in range(w)
            if img.getpixel((x, y))[1] > 140 and img.getpixel((x, y))[0] < 130)
sys.exit(0 if green > 20 else 1)
PY
}

for attempt in 1 2 3; do
  osascript -e 'quit app "AdbBle"' >/dev/null 2>&1 || true
  pkill -x AdbBle >/dev/null 2>&1 || true
  pkill -f AdbBleLiveActivities >/dev/null 2>&1 || true
  sleep 1
  open -a /Applications/AdbBle.app --args --simulate-call "$STATE"
  sleep 7
  screencapture -x "$OUT.full.png"
  if found "$OUT.full.png"; then
    break
  fi
  echo "attempt $attempt: no call capsule, retrying" >&2
done

python3 - "$OUT.full.png" "$OUT" <<'PY'
import sys
from PIL import Image
img = Image.open(sys.argv[1])
w, h = img.size
img.crop((0, 0, w, min(h, 600))).save(sys.argv[2])
print(sys.argv[2], img.size)
PY
