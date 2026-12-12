---
name: adbble
description: Controls paired Android phone via local adbble CLI (wireless ADB, /sdcard mount, file search/transfer, clipboard, logs) and self-activates when agent stalls on ADB/screen-timeout during any Android app dev — device offline/unauthorized, no devices/emulators found, waiting for device, adb connect/install hang or timeout, phone asleep/dozing, Mac display sleep. Use when ADB stuck, user wants wireless ADB or wake/stay-awake, or mount/search/transfer phone files.
---

# adbble — ADB Rescue + Phone Control

Same-UID `0600` socket to `AdbBle.app`. Non-TTY stdout = JSON: parse `ok`/`result`/`error.{code,message,exitCode,retryable,hint?}`, retry only if `retryable:true`. Mutating: `--dry-run` validates params/BLE/local paths only (no phone-side existence check; preview echoes params + resolved `dest`); `--idempotency-key K` **required on retries** of upload/download/caffeinate/disconnect — replays same key+params+`--wait` 10 min (`idempotency_conflict` if any differ); key on a read command = `invalid_params`. `--output json|text` aliases `--format` (`table`=`text`); `--no-input` accepted, CLI never prompts; `-q`/`--quiet` suppresses text-mode warnings, `--no-color` accepted (never colors).

## Self-Activation — Don't Wait To Be Named

Run rescue **unprompted**, mid-task, **any** Android app, on sight of: `device offline`/`unauthorized`/`no devices/emulators found`/`waiting for device`/`error: closed`; `adb connect`/`install`/Gradle hangs or times out after screen dark; `mWakefulness=Asleep|Dozing` or blank screen mid build/install/transfer; Mac display asleep mid-task; same ADB failure ×2 = stuck, stop blind retry.

**Loop (max 2 attempts → escalate with evidence, never loop):**

1. **Diagnose ≤30 s read-only:** emulator-only task / no physical phone intended → skip rescue entirely, say so. Else `adbble doctor` (trust `checks[]` — `ready:true` = control plane only, BLE/ADB separate), `adbble status`, `adb devices -l`. `S=$(adbble status | python3 -c "import sys,json;print(json.load(sys.stdin).get('result',{}).get('serial') or '')")` — empty `S` = ADB-down class (step 2), never invent a serial. `S` known → `adb -s "$S" shell dumpsys power | grep mWakefulness=`, `settings get system screen_off_timeout`, `settings get global stay_on_while_plugged_in`. Classify first.
2. **Fix by class, cheapest reversible:**
   - Exit `2`/`control_disabled` → user toggles **Local Agent Control** ON (**AdbBle Settings → AI Agentic**). No remote fix.
   - BLE down (exit `3`)/ADB down, phone reachable → `adbble adb connect --idempotency-key rescue-1` (idempotent; BLE CB04 `0x01` wakes wireless ADB, waits screen-on, retries once).
   - Phone `Dozing`/`Asleep`, ADB up → step 3.
   - `unauthorized`/Shizuku stopped/no-perm/`NO_WIFI`/wireless debugging off → human tap needed. Name exact tap; retry never fixes.
   - `screen_locked` (from `caffeinate`) → human unlocks Mac; retry never fixes.
   - `No route to host` → one `adb kill-server` restart **only if** TCP probe to phone port answers (stale route); else same-network error. Never `adbble adb disconnect`/kill-server-loop as fix — disconnect disables phone wireless ADB.
3. **Wake + stay awake — warned tier** (mutates phone settings, bypasses CLI dry-run/audit; restore exact step 5 mandatory). State file **before** any `put`; abort on bad reads; prior state file = restore it first (step 5), never overwrite:
   ```bash
   set -eu
   S=$(adbble status | python3 -c "import sys,json;print(json.load(sys.stdin).get('result',{}).get('serial') or '')")
   [ -n "$S" ] || { echo "no serial; classify per step 2 first"; exit 1; }
   STATE="$HOME/.local/state/adbble/wake-restore.env"
   [ ! -f "$STATE" ] || { echo "prior rescue state exists ($STATE): restore via step 5 before starting a new one"; exit 1; }
   adbble caffeinate --ttl 1800  # Mac awake, max 1800s
   ORIG_TIMEOUT=$(adb -s "$S" shell settings get system screen_off_timeout)
   ORIG_STAYON=$(adb -s "$S" shell settings get global stay_on_while_plugged_in)
   [[ "$ORIG_TIMEOUT" =~ ^[0-9]+$ && "$ORIG_STAYON" =~ ^[0-9]+$ ]] || { echo "bad/empty reads ($ORIG_TIMEOUT/$ORIG_STAYON); aborting before any put"; adbble caffeinate off; exit 1; }
   mkdir -p "$(dirname "$STATE")"; chmod 700 "$(dirname "$STATE")"
   (umask 077; printf 'ORIG_TIMEOUT=%s\nORIG_STAYON=%s\nSERIAL=%s\n' "$ORIG_TIMEOUT" "$ORIG_STAYON" "$S" > "$STATE")
   adb -s "$S" shell input keyevent 224  # Dozing/Asleep -> Awake
   adb -s "$S" shell settings put system screen_off_timeout 2147483647
   adb -s "$S" shell svc power stayon true
   ```
4. **Verify, resume once:** `adb -s "$S" get-state`=`device` **and** `mWakefulness=Awake` → rerun failed cmd once. Still stuck → stop, report evidence + human action.
5. **Restore always (incl. failure), from state file — not shell vars** (new shell/call won't have them):
   ```bash
   STATE="$HOME/.local/state/adbble/wake-restore.env"; . "$STATE"
   adb -s "$SERIAL" shell settings put system screen_off_timeout "$ORIG_TIMEOUT"
   adb -s "$SERIAL" shell settings put global stay_on_while_plugged_in "$ORIG_STAYON"
   adb -s "$SERIAL" shell settings get system screen_off_timeout  # read-back == $ORIG_TIMEOUT?
   adb -s "$SERIAL" shell settings get global stay_on_while_plugged_in  # read-back == $ORIG_STAYON?
   rm -f "$STATE"; adbble caffeinate off
   ```
   Exact restore only; `svc power stayon false` zeroes value, **not** a restore. State file missing but settings changed → say so in report with the manual restore commands; never claim restored unverified. Report changes/restores.

## Quick Start

```bash
adbble status
SERIAL=$(adbble adb connect | python3 -c "import sys,json; print(json.load(sys.stdin)['result']['serial'])")
adb -s "$SERIAL" shell getprop ro.product.model
```

## Setup (if `adbble` missing — no `sudo`, don't modify app internals)

```bash
mkdir -p ~/.local/bin && ln -sf /Applications/AdbBle.app/Contents/Helpers/adbble ~/.local/bin/adbble
stat -f '%OLp' "$HOME/Library/Application Support/AdbBle/control.sock"  # 0600 ok; missing=exit 2
mkdir -p ~/.agents/skills/adbble && ln -sf /Applications/AdbBle.app/Contents/Resources/SKILL.md ~/.agents/skills/adbble/SKILL.md
for dir in ~/.claude ~/.codex ~/.cursor ~/.gemini/antigravity; do [ -d "$dir" ] && mkdir -p "$dir/skills" && ln -sfn ~/.agents/skills/adbble "$dir/skills/adbble"; done
```

## Commands (full params: `adbble schema [method]` = source of truth; piped `--help` = index)

| Command | Purpose |
| :--- | :--- |
| `adbble status` / `doctor` | Link state / setup check |
| `adbble adb fetch-port` | Wake wireless ADB via BLE CB04 `0x01` → `ip`+`port` |
| `adbble adb connect` | Idempotent fetch-if-needed + connect → `serial` |
| `adbble caffeinate [--ttl N]` / `off` | Mac awake (def 600s, max 1800s, clamped+signaled) / release |
| `adbble mount [--headless]` | Mount `/sdcard` in Finder; `--headless` = loopback WebDAV URL only (rclone, no Finder mount) → see Folder Sync |
| `adbble files list <path> [--refresh]` | List dir (5-min cache) |
| `adbble files find [pat] [--root P] [--ext jpg,pdf]` | Metadata search (`--type/--min-size/--modified-after/--depth/--max-results/--timeout`) |
| `adbble files stat <path>` | Size/modified/staged bytes |
| `adbble files download <path...> [--dest DIR]` | →`~/Downloads`, waits (`--force`, per-path `errors[]`); `--waiting` = drain Share batch. Partial: `ok:false`/`partial_failure` **with** valid `result.downloaded` — keep successes, retry only `result.errors` paths |
| `adbble schema [method]` / `prompt` / `--version` | Typed schema (source of truth) / agent setup prompt / CLI+schema version |
| `adbble files upload <path...> [--dest /sdcard/path]` | →phone (def `/sdcard/Download`; `--wait`, `--force`) |
| `adbble logs [--tail N]` | Logs (def 40, max 200) |

**Tiers:** read = status/doctor/schema/logs/files.list|find|stat · write = adb fetch-port/connect, caffeinate, mount, files.download/upload · destructive = unmount, adb disconnect (server-gated `--yes`). rclone `sync`/`bisync` also destructive (see Folder Sync). mount/unmount are state-idempotent — no `--idempotency-key` needed.

## Folder Sync (rclone)

`mount --headless` serves WebDAV on loopback with no Finder mount (skips `webdavfs_agent`). Port is ephemeral — capture per run, never hardcode/persist it in config/launchd. Stop with `unmount` **only if** `alreadyMounted:false` (never yank a live Finder mount):

```bash
OUT=$(adbble mount --headless)
URL=$(printf '%s' "$OUT" | python3 -c "import sys,json;print(json.load(sys.stdin)['result']['url'])")
ALREADY=$(printf '%s' "$OUT" | python3 -c "import sys,json;print(json.load(sys.stdin)['result']['alreadyMounted'])")
rclone copy :webdav:/Pictures/nicole ~/Pictures/nicole --config /dev/null --webdav-url "$URL" --webdav-vendor other --transfers 4 --size-only --exclude '._*'
rclone copy ~/Music/Navidrome :webdav:/Music --config /dev/null --webdav-url "$URL" --webdav-vendor other --transfers 4 --size-only --exclude '._*'
[ "$ALREADY" = "False" ] && adbble unmount --yes
```

Flags form, not `:webdav,url=…:` config-string (rclone splits on the port colon). Safety: one-way `copy` (no deletes) = safe default. `sync`/`bisync` DELETE — `--dry-run` first, confirm direction + both paths with user. `--size-only` required (phone `PUT` sets mtime = upload time); `--exclude '._*'` skips AppleDouble. Any phone/local folder pair works — substitute paths freely.

Two traps from real runs: (1) An encrypted rclone config hangs forever on a password prompt in a non-interactive shell. `--config /dev/null` skips the user config entirely, and the flags form needs nothing from it. Always pass it in scripts and agent shells. (2) WebDAV paths are case-sensitive even though Android storage is not. `files stat` accepts any case and now returns the canonical path, so build rclone sources from the exact-case name in `files list` output, for example `/Pictures/Nicole`.

## Destructive (gated `--yes` — not routine, never a rescue fix)

`adbble adb disconnect --yes` (kill daemon + disable phone wireless ADB), `adbble unmount --yes`. Without `--yes` → structured `confirmation_required`.

## Files On Phone

Metadata only, no bytes → targeted `--root`, not `/`. `files download --dest`: keep under `~/Downloads` unless user named a dest (agent-chosen paths are a trust boundary; dry-run preview shows resolved dest). `truncated:true`/`errors[]` = partial: narrow/raise caps, distrust empty. `--refresh` after phone-side change. Semantic: words→tokens+`--ext` (PAN card → `find pan --ext jpg,jpeg,png,pdf`, then `card`); ambiguous → shortlist, never guess sensitive docs. Content (photo *of* X / PDF keyword): cap ≤25 files/≤100 MB → user shares contiguous slice → `download --waiting` → inspect locally (1 vision pass; PDF text+rank). `mount`+`fd` optional only.

## Exit Codes

`0` ok · `1` command/validation error (incl. `partial_failure`, `confirmation_required`, `wifi_ip_missing`) — route on `error.code`, not exit alone · `2` app down/control off · `3` BLE down. Follow `hint`/`next` when present.
