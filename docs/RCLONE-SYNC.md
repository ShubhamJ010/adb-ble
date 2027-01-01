# Sync folders with rclone

`adbble mount --headless` serves `/sdcard` via loopback WebDAV, no Finder mount. rclone copies folders either way from scripts, faster/cleaner than Finder mount (numbers: [PERFORMANCE_V2.md](PERFORMANCE_V2.md), Headless WebDAV for rclone).

Headless sync progress/result appears as the `headlessSync` activity widget (Device tab carousel and `⌃⌘W`), not a morph of the storage card. Saved folder rules (`adbble sync add|list|run|pause|resume|remove`, modes `copy` / `pull` / `bisync`, stored in `Application Support/AdbBle/folder-sync.json`) show in **Settings → Files → Folder Sync**. Every enabled rule runs over one shared headless WebDAV session per batch, with a single progress widget showing all queued folders (auto-open off by default; toggle in Settings). `--every 0` runs on every BLE connect; `--every 3h` / `3d` runs on connect when due and schedules a single wakeup while connected. Default excludes: `.DS_Store`, `._*`, `Icon␍`, and `.git/**`.

## Quick start (`adbble sync`)

```bash
# Phone Music -> Mac (one-way, never deletes)
adbble sync add ~/Music /Music --name music --mode pull --every 24h

# Two-way sync Ardia Sync with /Ardia on the phone
adbble sync add "~/Library/Mobile Documents/com~apple~CloudDocs/Ardia Sync" /Ardia --name ardia-sync --mode bisync --every 3h

# Two-way sync an Obsidian vault with /Documents/Obsidian
adbble sync add ~/Documents/Obsidian /Documents/Obsidian --name obsidian --mode bisync --every 3h

# Preview first-time bisync seed, then run
adbble sync run obsidian --dry-run --resync
adbble sync run obsidian --resync
```

## Before you start

- Local Agent Control on (Settings > AI Agentic; `adbble` = local control socket).
- rclone: `brew install rclone`.
- Same Wi-Fi, link live.

## Get the headless URL

Port ephemeral: capture/run, never hardcode/persist.

```bash
set -euo pipefail
OUT=$(adbble mount --headless --output json)
URL=$(printf '%s' "$OUT" | python3 -c "import sys,json;d=json.load(sys.stdin);assert d['ok'] and d['result'].get('url'),d;print(d['result']['url'])")
ALREADY=$(printf '%s' "$OUT" | python3 -c "import sys,json;print(json.load(sys.stdin)['result']['alreadyServing'])")
```

`alreadyServing:false` = this command started it: script owns/must stop it. `true` = Finder/earlier headless serving. Never stop others' server.

## Example: copy phone music to the Mac

Phone `Music` → Mac `~/Music`; phone unchanged.

```bash
rclone copy :webdav:/Music ~/Music --config /dev/null --webdav-url "$URL" --webdav-vendor other --transfers 4 --size-only --exclude '._*'
```

Any folder, e.g. one pictures subfolder:

```bash
rclone copy :webdav:/Pictures/<folder> ~/Pictures/<folder> --config /dev/null --webdav-url "$URL" --webdav-vendor other --transfers 4 --size-only --exclude '._*'
```

## Example: copy a Mac folder to the phone

```bash
rclone copy ~/Music/<folder> :webdav:/Music --config /dev/null --webdav-url "$URL" --webdav-vendor other --transfers 4 --size-only --exclude '._*'
```

`--size-only` matters most here: phone mtime = upload time, else rclone re-copies everything next run.

## Stop the server

```bash
if [ "$ALREADY" = "False" ]; then adbble unmount --yes; fi
```

Forgotten server self-stops after 30 min idle; chunks = activity, so long transfers safe.

## Rules that matter

- Flags form only: `:webdav,url=...:` breaks (rclone splits on port colon).
- Always `--config /dev/null`: encrypted personal config = password prompt = non-interactive hang.
- Always `--size-only` + `--exclude '._*'` (AppleDouble): skipping either = repeat copies/junk, every real run so far.
- `copy` safe, never deletes; `sync`/`bisync` delete destination. `--dry-run` first, check direction/both paths.
- Exact-case paths: Android accepts any case, WebDAV/rclone not reliably. `adbble files stat <path>` any case → canonical path. Build rclone paths verbatim from `files list`/`stat`, never lowercase guesses.

Link/build problems: [TROUBLESHOOTING.md](TROUBLESHOOTING.md).
