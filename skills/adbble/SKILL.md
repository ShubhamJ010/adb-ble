---
name: adbble
description: Control the paired Android phone over BLE and Wi-Fi via the local adbble CLI (fetch ADB port, connect/disconnect ADB, mount /sdcard, share files, sync clipboard, and read AdbBle logs). Use when the user asks to connect ADB wirelessly, run adb commands on their phone, mount phone storage, transfer files to/from Android, or debug AdbBle.
---

# adbble — Local AI Agent Control for AdbBle

`adbble` talks to `AdbBle.app` over a same-UID (`0600`) Unix domain socket. When stdout is not a TTY (e.g., called by an agent), it emits structured JSON automatically.

## Quick Start

```bash
# 1. Check link & ADB status
adbble status

# 2. Connect wireless ADB (wakes phone via BLE CB04 0x01 if needed, idempotent)
SERIAL=$(adbble adb connect | python3 -c "import sys,json; print(json.load(sys.stdin)['result']['serial'])")
adb -s "$SERIAL" shell getprop ro.product.model
```

## Secure Setup (If `adbble` Missing)

Never use `sudo`. Never modify `AdbBle.app` internals.

1. Link CLI from app bundle:
   ```bash
   mkdir -p ~/.local/bin && ln -sf /Applications/AdbBle.app/Contents/Helpers/adbble ~/.local/bin/adbble
   ```
2. Verify socket permissions (`0600`):
   ```bash
   stat -f '%OLp' "$HOME/Library/Application Support/AdbBle/control.sock"
   ```
   If missing (exit code `2`), ask the user to toggle **Local Agent Control** ON in **AdbBle Settings -> AI Agentic**.
3. Install skill globally and symlink to existing agent directories:
   ```bash
   mkdir -p ~/.agents/skills/adbble
   ln -sf /Applications/AdbBle.app/Contents/Resources/SKILL.md ~/.agents/skills/adbble/SKILL.md
   for dir in ~/.claude ~/.codex ~/.cursor ~/.gemini/antigravity; do
     [ -d "$dir" ] && mkdir -p "$dir/skills" && ln -sfn ~/.agents/skills/adbble "$dir/skills/adbble"
   done
   ```

## Commands

| Command | Purpose |
| :--- | :--- |
| `adbble status` | BLE, ADB, storage mount, and pending share state |
| `adbble adb fetch-port` | Wake wireless ADB via BLE and return `ip` + `port` |
| `adbble adb connect` | Idempotently fetch port if needed and run `adb connect` |
| `adbble adb disconnect` | Disconnect ADB, stop daemon, disable phone wireless ADB (destructive: `--yes`) |
| `adbble mount` / `unmount` | Mount (waits, returns `path`) or unmount phone `/sdcard` in Finder (`unmount` needs `--yes`) |
| `adbble share send <path...>` | Send files/folders to `/sdcard/Download` |
| `adbble share download` | Download waiting phone shares to `~/Downloads` |
| `adbble logs [--tail N]` | Read recent `AdbBle` logs (default 40, max 200) |
| `adbble caffeinate [--ttl N]` | Keep display awake while BLE connected (default 600s, max 1800s) |
| `adbble caffeinate off` | Release display-awake assertion |
| `adbble schema [method]` | Print machine-readable command schema (one method, e.g. `adbble schema adb.connect`) |

Use `--dry-run` on mutating commands to validate on the server (params, BLE, paths) without executing. Use `--idempotency-key KEY` on mutating calls you may retry — the same key replays the first result instead of duplicating work. Errors carry `code`/`message`/`exitCode`/`retryable`: retry only when `retryable` is true.

## Exit Codes

- `0`: Success
- `1`: Command or validation error (incl. `wifi_ip_missing`, `confirmation_required`)
- `2`: `AdbBle` not running or **Local Agent Control** disabled
- `3`: Phone BLE link disconnected
