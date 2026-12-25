# 0017 — Browser link timestamps without AppleScript

- Status: Accepted
- Date: 2026-12-25
- Related: ADR-011 (stream offer & media mirror; browser-tab reading amended here), [PROTOCOL.md](../PROTOCOL.md), [FLOWS.md](../FLOWS.md)

## Context

Under ADR-011, Mac→phone video handover read active browser tabs via `NSAppleScript` (`LocalMediaWatcher.browsers`, `extraBrowsers`, and `currentBrowserMedia`). That approach had three problems after commit `9faafb6` split browser video links out of Smart Stream into copied-link notifications (`LINK_ID`):

1. **Gecko browsers do not work.** Firefox, Zen, LibreWolf, and Waterfox do not expose active tab URLs over AppleScript, so `isBrowserBundleID` and `currentBrowserMedia` excluded them even though `MediaRemoteSource` already emits their `bundleID`, `title`, `artist`, and `posSec`.
2. **Unnecessary Automation prompts.** Because the user now manually copies the URL, AppleScript was only used to confirm that the copied URL matched the playing tab.
3. **CB03 / CB06 `LINK_ID` race.** Sending the link on CB03 (`postText`) alongside a `0x18` `mime=text/html` hint (`postStream`) caused two `LINK_ID` posts and two Open Graph fetches; if `postText` ran after `postStream`, it overwrote `"Resume m:ss"` with `0`.

## Decision

1. **Remove AppleScript tab reading completely.** Deleted `LocalMediaWatcher.browsers`, `extraBrowsersKey`, `configuredBrowsers`, and `currentBrowserMedia`. `LocalMediaWatcher.browserBundleIDs` is now a static set covering Safari, Chromium browsers (Chrome, Helium, Ardia, Arc, Brave, Edge, Vivaldi, Opera, Yab), and Gecko browsers (Firefox, Firefox Developer Edition, Firefox Nightly, Zen, LibreWolf, Waterfox).
2. **Send MediaRemote metadata with the copied URL.** `AppModel.stampCopiedLinkIfPlaying` runs synchronously with no network or Automation calls. When `streamSendResumePos` is on, the copied text is a single non-call URL, `lastMediaInfo.posSec > 5`, `playing.title` is non-empty, `playing.bundleID` is a known browser, and that browser is the frontmost app (`NSWorkspace.shared.frontmostApplication?.bundleIdentifier == playing.bundleID`), the Mac sends a `CB06 0x18` hint (`url`, `title: playing.title`, `pos: playing.posSec`, `mime: "text/html"`).
3. **Show immediately, drop on title mismatch.** `HandoverNotifications.postStream` (`mime=text/html`) cancels `STREAM_ID`, posts the plain `LINK_ID` banner immediately with `"Resume m:ss"` / `"Open · m:ss"` (no URL-path list, works on any SPA/login-walled streaming site offline or without OG tags), and runs the single existing `fetchPreview` call. When a preview title comes back, Android treats bare site/host titles (`og:title == og:site_name` or host) as uninformative and otherwise checks `titlesMatch(preview.title, title)` (token overlap with digit-mismatch guard): mismatch drops the timestamp, match keeps it (and appends `?t=<posSec>s` to YouTube watch/`youtu.be` tap intents).
4. **Deduplicate CB03 against CB06 `0x18`.** `postStream` records `pendingHintUrl` and `pendingHintAtMs`. When `postText` receives a matching URL (ignoring `t=`) within 5 seconds (`HINT_DEDUPE_MS`), it returns immediately without overwriting `LINK_ID` or triggering a second Open Graph fetch.

## Alternatives Considered

- **Keep AppleScript and add Gecko fallbacks:** Rejected. Maintains two code paths and still triggers macOS Automation prompts for Chromium/Safari users when AppleScript is no longer needed to obtain the URL.
- **Video-URL heuristic only (no title check):** Rejected. Copying a different YouTube video from a second tab in the same browser would silently attach the first video's timestamp.
- **Fetch Open Graph titles on the Mac before writing CB03:** Rejected. Delays clipboard sync on the Mac and duplicates work Android already performs on `handoverExecutor`.

## Consequences

- Zero AppleScript, zero macOS Automation permission prompts, and full support for Safari, Chromium forks, and Gecko browsers (Firefox, Zen, LibreWolf, Waterfox).
- No false timestamps when copying an unrelated link or a different video tab while a browser is playing.
- No new BLE characteristic, UUID, opcode, or background timer.
- **Known limit:** Title verification uses ASCII token overlap on a fetchable Open Graph or HTML `<title>` on the phone. Pages whose OG title is absent or equals the site/host name keep the active tab's timestamp; non-Latin titles fall back to exact/substring match.
- **Known limit:** Background/scripted copies while the playing browser is not frontmost skip the timestamp hint.
- **Note:** Held clips queued while the phone screen is off still bypass `prepareOutgoingClip` when flushed (`AppModel+Clipboard.swift`).
