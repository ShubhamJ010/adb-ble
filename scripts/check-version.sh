#!/usr/bin/env bash
# Verify every version carrier (AndroidManifest, SetupConfig, ControlProtocol
# schemaVersion, app + extension Info.plists) shares one version, and (when
# given a tag or version arg) matches that release version.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
EXPECTED="${1:-}"
EXPECTED="${EXPECTED#v}"

python3 - "$ROOT" "$EXPECTED" <<'PY'
import plistlib, re, sys
from pathlib import Path

root = Path(sys.argv[1])
expected = sys.argv[2]

manifest = (root / "android/src/main/AndroidManifest.xml").read_text()
setup = (root / "mac/Sources/AdbBle/Core/Setup/SetupConfig.swift").read_text()
control = (root / "mac/Sources/AdbBleControl/ControlSocketConfig.swift").read_text()
plist = plistlib.loads((root / "mac/Resources/Info.plist").read_bytes())
ext_plists = {
    "APKPreview": root / "mac/APKQuickLook/Preview-Info.plist",
    "APKThumbnail": root / "mac/APKQuickLook/Thumbnail-Info.plist",
    "ShareExtension": root / "mac/ShareExtension/Info.plist",
    "LiveActivityExtension": root / "mac/LiveActivityExtension/Info.plist",
}

def grab(pattern, text, label):
    m = re.search(pattern, text)
    if not m:
        sys.exit(f"error: missing {label}")
    return m.group(1)

apk_code = grab(r'android:versionCode="(\d+)"', manifest, "AndroidManifest versionCode")
apk_name = grab(r'android:versionName="([^"]+)"', manifest, "AndroidManifest versionName")
cfg_code = grab(r'bundledAppVersionCode\s*=\s*(\d+)', setup, "SetupConfig bundledAppVersionCode")
cfg_name = grab(r'bundledAppVersionName\s*=\s*"([^"]+)"', setup, "SetupConfig bundledAppVersionName")
mac_name = str(plist.get("CFBundleShortVersionString", ""))
mac_code = str(plist.get("CFBundleVersion", ""))
ctrl_name = grab(r'schemaVersion\s*=\s*"([^"]+)"', control, "ControlProtocol schemaVersion")

names = {"AndroidManifest": apk_name, "SetupConfig": cfg_name, "Info.plist": mac_name, "ControlProtocol": ctrl_name}
codes = {"AndroidManifest": apk_code, "SetupConfig": cfg_code, "Info.plist": mac_code}
for label, path in ext_plists.items():
    ext = plistlib.loads(path.read_bytes())
    names[label] = str(ext.get("CFBundleShortVersionString", ""))
    codes[label] = str(ext.get("CFBundleVersion", ""))

if len(set(names.values())) != 1 or not apk_name:
    sys.exit(f"error: versionName mismatch: {names}")
if len(set(codes.values())) != 1 or not apk_code:
    sys.exit(f"error: versionCode/build mismatch: {codes}")
if expected and apk_name != expected:
    sys.exit(f"error: tag/expected version '{expected}' != repo version '{apk_name}'")

print(f"version ok: {apk_name} ({apk_code})")
PY
