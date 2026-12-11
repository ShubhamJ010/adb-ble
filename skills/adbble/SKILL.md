---
name: adbble
description: Control the paired Android phone over BLE and Wi-Fi via the local adbble CLI (fetch ADB port, connect/disconnect ADB, mount /sdcard, search phone storage by name or content, share files, sync clipboard, and read AdbBle logs). Use when the user asks to connect ADB wirelessly, run adb commands on their phone, mount phone storage, find a file/photo/PDF on the phone by name or by what it contains, transfer files to/from Android, or debug AdbBle.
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
| `adbble files upload <path...> [--dest /sdcard/path]` | Send files/folders to phone (default `/sdcard/Download`; `--wait` awaits completion, `--force` overwrites) |
| `adbble doctor` | Setup check: socket file/perms locally, then app reachability, BLE, ADB (exit 0 iff ready) |
| `adbble --version` | CLI + schema version |
| `adbble files list <path> [--refresh]` | List one phone directory (read-only, 5-min cache) |
| `adbble files find [pattern] [flags]` | Metadata search: `--root`, `--ext jpg,pdf`, `--type file\|dir`, `--min-size 1MB`, `--modified-after 2026-01-01`, `--depth`, `--max-results`, `--timeout N` |
| `adbble files stat <path>` | Stat one phone path (size, modified, staged bytes) |
| `adbble files download <phone-path...> [--dest DIR]` | Download phone files/dirs, waiting for completion (default `~/Downloads`; `--force` overwrites; per-path `errors[]` on partial failure) |
| `adbble files download --waiting` | Pull waiting Share Sheet batch to `~/Downloads`; phone copies deleted on success (`--wait` awaits) |
| `adbble logs [--tail N]` | Read recent `AdbBle` logs (default 40, max 200) |
| `adbble caffeinate [--ttl N]` | Keep display awake while BLE connected (default 600s, max 1800s) |
| `adbble caffeinate off` | Release display-awake assertion |
| `adbble schema [method]` | Print machine-readable command schema (one method, e.g. `adbble schema adb.connect`) |

Use `--dry-run` on mutating commands to validate on the server (params, BLE, paths) without executing. Use `--idempotency-key KEY` on mutating calls you may retry — the same key+params replays the first result instead of duplicating work (same key with different params is an `idempotency_conflict`). Errors carry `code`/`message`/`exitCode`/`retryable`/`hint`: retry only when `retryable` is true, and follow `hint`/`next` when present. Piped `--help` returns a lightweight command index; `adbble schema [method]` returns the full typed schema.

One-shot chain (ADB initially disconnected):

```bash
SERIAL=$(adbble adb connect | python3 -c "import sys,json; print(json.load(sys.stdin)['result']['serial'])")
HIT=$(adbble files find pan --ext jpg,pdf)
adbble files download "/Pictures/<name from HIT>"   # or: adb -s "$SERIAL" pull /sdcard/<path> ~/Downloads/
```

## Finding Files On The Phone

Metadata search is listings-only (no file bytes move). Prefer targeted roots over `/` — full-tree walks cost phone battery/network. `truncated:true` or non-empty `errors[]` means partial: narrow `--root` or raise caps, don't trust empty results blindly. Repeat searches reuse the 5-min listing cache; pass `--refresh` after phone-side changes.

Semantic (by name hints): expand the user's words into tokens + ext, rank hits by name/path/date yourself, e.g. "mother's PAN card, img or pdf": `files find pan --ext jpg,jpeg,png,pdf` then `files find card --ext jpg,jpeg,png,pdf`. Ambiguous hits: show the shortlist (path/size/date), don't guess sensitive documents.

Content search ("photo containing a kitten", "life-insurance PDF", "PAN written in IMG_1234"): filename metadata can't answer these — probe contents locally:

1. Scope: `files find whatsapp --type dir` under `/Pictures` `/DCIM` (or the folder the user named), else ladder `/Pictures` `/DCIM` `/Download` `/Documents`. Cap shortlist ≤25 files / ≤100 MB; over cap, narrow by date/subfolder.
2. Ask the user to batch-share a **contiguous/recent** slice (e.g. "share the last ~15 images from WhatsApp Images") — scattered filenames are tedious to pick on Android. Then pull it with `files download --waiting`; lands in `~/Downloads`.
3. Inspect locally only: images → labeled contact-sheet montage, 1 vision pass enumerating ALL matches; PDFs → text extraction + local keyword rank (query + synonyms: policy/premium/sum assured), vision only for scanned/no-text top pages.
4. Report every hit with evidence (filename + frame/page snippet). No hit → show shortlist, offer to widen. Never probe the whole storage unasked.

Optional accelerator: if `fd` is installed on the Mac, `adbble mount` + `fd pattern /Volumes/<mount>` works too (warm pass first — cold mount listings can miss entries). The CLI works identically without `fd`; never require it.

## Exit Codes

- `0`: Success
- `1`: Command or validation error (incl. `wifi_ip_missing`, `confirmation_required`)
- `2`: `AdbBle` not running or **Local Agent Control** disabled
- `3`: Phone BLE link disconnected
