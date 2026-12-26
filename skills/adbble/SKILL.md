---
name: adbble
description: Controls paired Android phone via local adbble CLI (wireless ADB, app setup/reinstall/add phone, /sdcard mount, file search/transfer, clipboard, logs). Self-activates when Android dev stalls on ADB/screen timeout: device offline/unauthorized, no devices/emulators found, waiting for device, adb connect/install hang, phone asleep/dozing, Mac display asleep. Use for stuck ADB, wireless ADB, app setup/reinstall/add phone, wake/stay-awake, mount/search/transfer.
---

# adbble — ADB Rescue + Phone Control

Same-UID `0600` socket to `AdbBle.app`. Non-TTY stdout = JSON: parse `ok`/`result`/`error.{code,message,exitCode,retryable,hint?}`/`next[]`; retry only if `retryable:true`. `--dry-run` (mutating): validates params/BLE/paths, never executes/wakes. Files preview: stat only if serving (4s cap; HTTP 404 = `missing`, other = `phoneCheckError` + no verdict); mount preview +`headless`/`alreadyServing`/`url`/`path`. `--idempotency-key K` required on retries (upload/download/caffeinate/disconnect): replays same key+params+`--wait` 10 min (`idempotency_conflict` if any differ); key on read = `invalid_params`. `--output json|text` aliases `--format` (`table`=`text`); `--no-input` accepted, never prompts; `-q`/`--quiet` suppresses text warnings; `--no-color` accepted (never colors).

## Self-Activation — Don't Wait To Be Named

Run rescue **unprompted**, mid-task, any Android app, on: `device offline`/`unauthorized`/`no devices/emulators found`/`waiting for device`/`error: closed`; `adb connect`/`install`/Gradle hang/timeout after screen dark; `mWakefulness=Asleep|Dozing`/blank screen mid build/install/transfer; Mac display asleep mid-task; same ADB failure ×2 = stuck, stop blind retry.

**Loop (max 2 attempts, escalate with evidence, never loop):**

1. **Diagnose ≤30 s read-only:** emulator-only/no phone intended → skip, say so. Else `adbble doctor` (trust `checks[]`; `ready:true` = control plane only, BLE/ADB separate), `adbble status`, `adb devices -l`. `S=$(adbble status | python3 -c "import sys,json;print(json.load(sys.stdin).get('result',{}).get('serial') or '')")`: empty `S` = ADB-down (step 2), never invent serial. Known `S` → `adb -s "$S" shell dumpsys power | grep mWakefulness=`, `settings get system screen_off_timeout`, `settings get global stay_on_while_plugged_in`. Classify first.
2. **Fix by class, cheapest reversible:**
   - Exit `2`/`control_disabled` → user enables **Local Agent Control** (**Settings → AI Agentic**). No remote fix.
   - BLE down (exit `3`)/ADB down, phone reachable → `adbble adb connect --idempotency-key rescue-1` (idempotent; BLE CB04 `0x01` wakes wireless ADB, waits screen-on, retries once).
   - Phone `Dozing`/`Asleep`, ADB up → step 3.
   - `unauthorized`/Shizuku stopped/no-perm/`NO_WIFI`/wireless debugging off → human tap (name it); retry never fixes.
   - `screen_locked` (from `caffeinate`) → human unlocks Mac; retry never fixes.
   - `No route to host` → one `adb kill-server` **only if** TCP probe to phone port answers (stale route); else same-network error. Never `adbble adb disconnect`/kill-server loop: disconnect disables phone wireless ADB.
3. **Wake + stay awake (warned tier)** mutates settings, bypasses dry-run/audit; step 5 restore mandatory. Save state **before** any `put`; abort on bad reads; existing state = restore first, never overwrite:
   ```bash
   set -eu
   S=$(adbble status | python3 -c "import sys,json;print(json.load(sys.stdin).get('result',{}).get('serial') or '')")
   [ -n "$S" ] || { echo "no serial; classify per step 2 first"; exit 1; }
   STATE="$HOME/.local/state/adbble/wake-restore.env"
   [ ! -f "$STATE" ] || { echo "prior rescue state exists ($STATE): restore via step 5 before starting a new one"; exit 1; }
   adbble caffeinate --ttl 1800  # max 1800s
   ORIG_TIMEOUT=$(adb -s "$S" shell settings get system screen_off_timeout)
   ORIG_STAYON=$(adb -s "$S" shell settings get global stay_on_while_plugged_in)
   [[ "$ORIG_TIMEOUT" =~ ^[0-9]+$ && "$ORIG_STAYON" =~ ^[0-9]+$ ]] || { echo "bad/empty reads ($ORIG_TIMEOUT/$ORIG_STAYON); aborting before any put"; adbble caffeinate off; exit 1; }
   mkdir -p "$(dirname "$STATE")"; chmod 700 "$(dirname "$STATE")"
   (umask 077; printf 'ORIG_TIMEOUT=%s\nORIG_STAYON=%s\nSERIAL=%s\n' "$ORIG_TIMEOUT" "$ORIG_STAYON" "$S" > "$STATE")
   adb -s "$S" shell input keyevent 224  # -> Awake
   adb -s "$S" shell settings put system screen_off_timeout 2147483647
   adb -s "$S" shell svc power stayon true
   ```
4. **Verify, resume once:** `adb -s "$S" get-state` = `device` **and** `mWakefulness=Awake` → rerun failed cmd once. Still stuck → stop, report evidence + human action.
5. **Restore always (incl. failure), from state file, not shell vars** (new shell lacks them):
   ```bash
   STATE="$HOME/.local/state/adbble/wake-restore.env"; . "$STATE"
   adb -s "$SERIAL" shell settings put system screen_off_timeout "$ORIG_TIMEOUT"
   adb -s "$SERIAL" shell settings put global stay_on_while_plugged_in "$ORIG_STAYON"
   adb -s "$SERIAL" shell settings get system screen_off_timeout  # == $ORIG_TIMEOUT?
   adb -s "$SERIAL" shell settings get global stay_on_while_plugged_in  # == $ORIG_STAYON?
   rm -f "$STATE"; adbble caffeinate off
   ```
   Exact values only; `svc power stayon false` zeroes, not restore. State missing/settings changed → report + manual commands; never claim unverified restore. Report changes/restores.

## Quick Start

```bash
adbble status
SERIAL=$(adbble adb connect | python3 -c "import sys,json; print(json.load(sys.stdin)['result']['serial'])")
adb -s "$SERIAL" shell getprop ro.product.model
```

## Setup (if `adbble` missing — no `sudo`, don't modify app internals)

```bash
mkdir -p ~/.local/bin && ln -sf /Applications/AdbBle.app/Contents/Helpers/adbble ~/.local/bin/adbble
stat -f '%OLp' "$HOME/Library/Application Support/AdbBle/control.sock"  # 0600; missing=exit 2
mkdir -p ~/.agents/skills/adbble && ln -sf /Applications/AdbBle.app/Contents/Resources/SKILL.md ~/.agents/skills/adbble/SKILL.md
for dir in ~/.claude ~/.codex ~/.cursor ~/.gemini/antigravity; do [ -d "$dir" ] && mkdir -p "$dir/skills" && ln -sfn ~/.agents/skills/adbble "$dir/skills/adbble"; done
```

## Phone App Setup / Update / Reinstall / Add Phone (`adbble --setup`)

CLI version of the app's Setup wizard. Works over USB ADB (no BLE needed). Result carries `next[]`; failures carry `error.code` + `next[]` user steps — relay them, then rerun after the user acts.

```bash
adbble --setup                                         # default intent add: attached unregistered phone
adbble --setup --serial <serial>                       # pick target when multiple phones attached
adbble --setup --intent update --serial <serial>       # replace app, keep phone app data
adbble --setup --intent reinstall --yes                # uninstall then install (erases phone app settings)
adbble --setup --connect 192.168.1.80:37000            # add over Wireless debugging (already paired)
adbble --setup --pair 192.168.1.80:37001 --code 123456 --connect 192.168.1.80:37000
adbble --setup --shizuku                               # also install + start Shizuku (recommended thedjchi fork)
```

- Flow: optional pair/connect -> find phone -> verify bundled signed APK -> (reinstall: uninstall) -> install APK -> grant permissions/start service -> write Mac pair token -> apply settings -> register phone. Never touches the app's Setup UI.
- Guidance codes: `no_device` (USB or --connect steps), `device_unauthorized` (approve debugging prompt), `device_offline`, `device_not_found` (bad --serial), `multiple_devices` (pass --serial), `already_setup` (use --intent update or reinstall --yes), `apk_missing`/`bad_signature` (rebuild), `install_failed`, `signature_mismatch` (another signing key -> reinstall --yes), `pair_failed`/`connect_failed` (wireless address/code/Wi-Fi), `confirmation_required` (reinstall needs --yes), `adb_missing`.
- Settings defaults on: notifications, battery whitelist, quick tile. Flags to disable: `--no-notifications`, `--no-battery-whitelist`, `--no-quick-tile`; `--suppress-copied-popup` turns on copied-toast silencing (default off).
- Result: `completed`, `step:"done"`, `intent`, `device{serial,name,model,identity,registered}`, `installed`, `versionCode`, `versionName`, `permissionsFailed[]`, `preferences{option:applied|already_pinned|skipped|failed}`, `shizuku?`, `warnings[]`, `message`, `next[]`.
- `--dry-run` validates params and shows `intent`/`requiresConfirmation` without touching the phone.

## Shizuku (wireless ADB wake) — `adbble shizuku`

Wireless ADB wake needs Shizuku (or Sui) running and allowed on the phone. BLE works without it. When Shizuku is missing, `adbble shizuku [--serial S]` downloads the recommended **thedjchi fork** (`https://github.com/thedjchi/Shizuku/releases/latest`: Watchdog restarts it, start on boot, TCP mode), installs it over ADB, runs Shizuku's ADB start command, and grants AdbBle access.

- Result: `installed`, `alreadyInstalled`, `started`, `version`, `message`, `next[]`. `ok:true` with `started:false` means installed but the user must start it on the phone — relay `next[]`.
- Existing Shizuku/Sui is kept; `adbble shizuku` only starts it and grants access.
- Codes: `no_device`, `device_unauthorized`, `device_offline`, `multiple_devices`, `device_not_found`, `shizuku_download_failed` (no internet; manual APK link), `shizuku_install_failed` (uninstall another build for `moe.shizuku.privileged.api` first).

## Commands (full params: `adbble schema [method]` = source of truth; piped `--help` = index)

| Command | Purpose |
| :--- | :--- |
| `adbble status` / `doctor` | Link/setup; +`screenOn`, `foregroundApp` (frontmost/last-resumed), `previousApp` if known (omit = unknown/no Usage Access; hidden if `screenOn:false`) |
| `adbble adb fetch-port` | Wake wireless ADB via BLE CB04 `0x01` → `ip`+`port` |
| `adbble adb connect` | Idempotent fetch-if-needed + connect → `serial` |
| `adbble caffeinate [--ttl N]` / `off` | Mac awake (def 600s, max 1800s, clamped+signaled) / release |
| `adbble mount [--headless]` | Mount `/sdcard`; `--headless` = loopback WebDAV URL only (rclone) → Folder Sync |
| `adbble files list <path> [--refresh]` | List dir (5-min cache) |
| `adbble files find [pat] [--root P] [--ext jpg,pdf]` | Metadata search (`--type/--min-size/--modified-after/--depth/--max-results/--timeout`) |
| `adbble files stat <path>` | Size/modified/staged bytes |
| `adbble files download <path...> [--dest DIR]` | →`~/Downloads`, waits (`--force`, `errors[]`); `--waiting` = drain Share batch. Partial: `ok:false`/`partial_failure` + valid `result.downloaded`: keep successes, retry `result.errors` only |
| `adbble schema [method]` / `prompt` / `--version` | Typed schema (source) / setup prompt / CLI+schema version |
| `adbble files upload <path...> [--dest /sdcard/path]` | →phone (def `/sdcard/Download`; `--wait`, `--force`) |
| `adbble logs [--tail N]` | Logs (def 40, max 200) |
| `adbble stream <path\|url> [--pos SEC]` / `stream stop` | Offer Mac video (mkv/mp4/mov/webm/avi/m4v)/web URL: tap banner, zero-copy LAN; `--pos` resume s (def: current Mac position if mirror title matches; phone must honor `position` extra); `stop` ends |
| `adbble mirror [--app <pkg>]` / `mirror --close` | Open native mirror window; `--app com.whatsapp` shows only that app on a virtual display while the phone stays usable; omit `--app` for full-display mirror; `--close` stops it |
| `adbble --setup [--intent add\|update\|reinstall]` | Setup wizard for agents: install/update/reinstall app, link, apply settings, register phone; `--serial`, `--pair`/`--code`/`--connect`, `--shizuku`; reinstall needs `--yes`; returns `next[]` guidance |
| `adbble shizuku [--serial <serial>]` | Install (recommended thedjchi fork) and/or start Shizuku over ADB; grants AdbBle access; `next[]` if the service needs a manual start |

**Tiers:** read=status/doctor/schema/logs/files.list|find|stat · write=fetch-port/connect/caffeinate/mount/download/upload/stream/stop/setup(add|update)/shizuku · destructive=unmount/disconnect/setup reinstall (gated `--yes`), rclone `sync`/`bisync`. mount/unmount idempotent, no key.

## Folder Sync (rclone)

`mount --headless` = loopback WebDAV only, no Finder/`webdavfs_agent`. Port ephemeral: capture/run, never persist (config/launchd). `unmount --yes` only if `alreadyServing:false`; `true` (`servingMode` = `finder|headless|starting`) = other's server, never yank.

```bash
set -euo pipefail
OUT=$(adbble mount --headless --output json)
URL=$(printf '%s' "$OUT" | python3 -c "import sys,json;d=json.load(sys.stdin);assert d['ok'] and d['result'].get('url'),d;print(d['result']['url'])")
ALREADY=$(printf '%s' "$OUT" | python3 -c "import sys,json;print(json.load(sys.stdin)['result']['alreadyServing'])")
rclone copy :webdav:/Pictures/<folder> ~/Pictures/<folder> --config /dev/null --webdav-url "$URL" --webdav-vendor other --transfers 4 --size-only --exclude '._*'
rclone copy ~/Music/<folder> :webdav:/Music --config /dev/null --webdav-url "$URL" --webdav-vendor other --transfers 4 --size-only --exclude '._*'
if [ "$ALREADY" = "False" ]; then adbble unmount --yes; fi
```

Real-run traps:

- Flags only: `:webdav,url=…:` breaks (rclone splits on port colon).
- `--config /dev/null` always: encrypted config = password prompt = hang (non-interactive).
- `--size-only` always: phone `PUT` mtime = upload time, else re-copies next run.
- `--exclude '._*'` always: skips AppleDouble.
- `copy` safe/no deletes; `sync`/`bisync` DELETE: `--dry-run` first, confirm direction+paths.
- Case: Android insensitive, WebDAV/rclone not reliably. `files stat` any case → canonical path; build paths verbatim from `files list`/`stat` (e.g. `/Pictures/<folder>`), never lowercase guesses.

## Destructive (gated `--yes` — not routine, never a rescue fix)

`adbble adb disconnect --yes` (kill daemon + disable phone wireless ADB), `adbble unmount --yes`, `adbble --setup --intent reinstall --yes` (uninstalls phone app first, erases its settings). Without `--yes` → `confirmation_required`.

## Files On Phone

Metadata only: targeted `--root`, not `/`. `download --dest`: stay `~/Downloads` unless user-named (agent paths = trust boundary; dry-run shows dest). `truncated:true`/`errors[]` = partial: narrow/raise caps, distrust empty. `--refresh` after phone change. Semantic: words→tokens+`--ext` (PAN→`find pan --ext jpg,jpeg,png,pdf`, then `card`); ambiguous→shortlist, never guess sensitive docs. Content (photo *of* X/PDF keyword): ≤25 files/≤100 MB → user shares contiguous slice → `download --waiting` → local inspect (1 vision pass; PDF text+rank). `mount`+`fd` optional.

## Folder sync (`adbble sync`)

Saved Mac ↔ Android rules over headless WebDAV (`Application Support/AdbBle/folder-sync.json`, also listed in `Settings > Folder Sync`). Excludes `.DS_Store`, `._*`, `Icon␍`, and `.git/**` by default. Missing rclone `bisync` state auto-resyncs once on normal runs; first-time `--dry-run` needs `--resync`.

```bash
adbble sync list --output json
adbble sync add <mac-path> <phone-path> --mode copy|pull|bisync --every 3d|3h|30m|0 --on-connect --dry-run
adbble sync run <id> --dry-run [--resync]   # preview only (no state/tag mutation); add --resync before first seed
adbble sync run <id> [--resync]             # copy (Mac->phone), pull (phone->Mac), or bisync (--resync seeds baseline)
adbble sync pause <id> | resume <id>
adbble sync remove <id> --yes               # removes rule only; never deletes files
```

## Exit Codes

`0` ok · `1` command/validation (incl. `partial_failure`, `confirmation_required`, `wifi_ip_missing`): route on `error.code` · `2` app down/control off · `3` BLE down. Follow `hint`/`next`.
