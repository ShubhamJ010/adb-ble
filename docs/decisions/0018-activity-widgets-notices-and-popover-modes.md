# 0018 — Activity widgets, notices, and popover modes

- Status: Accepted
- Date: 2026-12-26
- Related: [ADR-008](0008-bidirectional-share-flow.md) (share transfer UI amended here; floating pill superseded), [ADR-011](0011-mac-to-phone-stream-offer-and-media-mirror.md) (media widget), [ARCHITECTURE.md](../ARCHITECTURE.md), [FLOWS.md](../FLOWS.md), [PROTOCOL.md](../PROTOCOL.md)

## Context

Transient Mac UI had grown into separate surfaces with separate placement and lifecycle rules:

- Floating call pill, transfer pill, and drop-hint stack lived under `App/Notify/` and `App/Components/AppNoticeBanner.swift`.
- Media playback had its own widget, while phone-app update/error notices appeared as bottom banners.
- On macOS 27.3+, Live Activities replaced call/transfer pills, but the code still fell back to a pill when an activity was disabled, refused, or hidden.
- There was no single place to see all current activity and notice state, and headless rclone transfers morphed the storage mount card into a sync card.

That made the UI inconsistent: call/transfer controls, result timers, hover behaviour, and auto-dismiss rules were duplicated, and adding another transient element meant another floating panel.

## Decision

### 1. One activity widget descriptor and carousel

`App/Components/ActivityWidgetPanel.swift` owns a single `ActivityWidget` descriptor list (`all`) in fixed order:

1. `call`
2. `transfer`
3. `headlessSync`
4. `media`
5. `noticeCaffeinate`
6. `noticePhoneUpdate`
7. `noticeError`

Each descriptor has a cheap `isActive` predicate, a tint, and a lazy view builder so observation never allocates SwiftUI view trees. Adding a future widget requires one `all` entry.

`ActivityWidgetPanel` is placed above `telemetryCard` in the Device shade and reused verbatim by the `⌃⌘W` widgets-only popover:

- One active widget renders alone with no indicator.
- Multiple widgets render in a horizontal viewport with a local scroll monitor on the hit view, axis locking, edge damping (`0.25`), commit distance (`54` pt) or velocity (`220`), and a spring (`response: 0.30`, `dampingFraction: 0.84`).
- Off-centre cards scale (`1 - dist * 0.032`), fade (`1 - dist * 0.35`), and blur (`dist * 1.6`). A 44×2.5 elastic sliver indicator cycles to the next widget on tap.
- Reduce Motion skips transforms, blur, and gradient motion; index changes play a `.levelChange` haptic.

### 2. Edge-triggered auto-open

Only `call`, `transfer`, and `headlessSync` have `autoOpen: true`.

`AdbBleApp.observeWidgets()` tracks `previousActiveWidgetIDs`, baselined at launch so a pre-existing state does not open a launch popup. On an inactive→active transition for an auto-open widget:

- If the popover is closed, set `wasAutoOpenedPopover = true` and `showPopover(mode: .widgets)`.
- If the popover is already open, only set `widgetFocus.requestedWidgetID` to jump the carousel without rebuilding the popover.

An auto-opened `.widgets` popover closes when the active widget set becomes empty. A user-opened `.widgets` popover stays open and shows `NoticeCard` (`No active widgets` / `Calls, transfers, sync, media & notices appear here`).

Media, caffeinate, phone-update, and error notices never auto-open.

### 3. Notices and hover-paused TTLs

All notices use the shared `NoticeCard` primitive. `AutoDismissModifier` pauses its task while the pointer hovers the card and restarts the full delay on exit; key or delay changes reset the task. Explicit dismiss actions and TTL expiry clear the owning model state (`phoneUpdateState`, `errorText`, or `dismissTransfer()`).

| Widget | Auto-dismiss | Dismiss behaviour |
|--------|--------------|-------------------|
| Phone app update in flight | None | No dismiss while updating |
| Phone app update succeeded | 5 s | `Done` action or timer clears `phoneUpdateState` |
| Phone app update failed | 8 s | `Retry` action only; timer clears `phoneUpdateState` |
| Error notice | 8 s | close button or timer clears `errorText` |
| Transfer progress/installing/awaiting acceptance | None | `Cancel` or `Accept`/`Reject` |
| Transfer succeeded | 5 s; 10 s when `installURL != nil` | `Install` (APK), `Finder` (incoming), or `Dismiss` (outgoing); timer calls `dismissTransfer()` |
| Transfer failed | 8 s | `Retry` action only; timer calls `dismissTransfer()` |
| Caffeinate notice | None | `TimelineView` updates every 15 s; `Stop` calls `stopCaffeinate` |

Transfer widget actions: `Cancel` during progress/installing, `Accept` plus `Reject` while awaiting acceptance, `Install` for a succeeded APK, `Finder` for a succeeded incoming share, `Dismiss` for a succeeded outgoing send, and `Retry` on failure. Call widget actions: ringing shows green `Answer`/`Decline`; active shows red `End`; cached contact avatar is loaded by `contactHash`.

### 4. Live Activities toggle and no fallback

`Settings > General > System` shows `Live Activities for calls & transfers` on macOS 27.3+ (default on; subtitle `Off uses the built-in widgets popover (⌃⌘W)`). The row is compiled out under `NO_LIVE_ACTIVITIES`.

`AppModel.usesLiveActivities` is true only on macOS 27.3+ when the toggle is on. Pre-27.3 and `NO_LIVE_ACTIVITIES` always use widgets. While `usesLiveActivities` is true, the call and transfer widget cards are absent from `ActivityWidget.all` active checks.

`LiveActivityManager` also requires system Live Activities to be enabled (`activitiesEnabled`) and the toggle on. Turning the setting off ends active activities and lets the widgets take over. On 27.3+ with the toggle on, there is no pill or widget fallback: if system Live Activities are disabled the manager ends the current activity without starting a fallback (re-enabling can start it again for the same feature); if an activity start is refused or the user hides/dismisses the activity, that call/transfer has no transient card for the rest of that feature instance (the refusal or dismissal is latched until the feature ends). The user turns the toggle off to use widgets. Manager terminal self-end timings remain separate from widget TTLs: succeeded without install 6 s, succeeded with install 60 s, failed 60 s.

### 5. Popover modes

`MenuBarView` switches on `PopoverMode`:

- `.full`: header plus notifications panel or device shade. Battery flight animation only runs in `.full` with notifications dismissed.
- `.mount`: `DeviceStorageCard` only. `⌃⌘M` toggles storage mount and shows `.mount`; if already open in `.mount`, it stays open while the card morphs between mount/eject.
- `.widgets`: `ActivityWidgetPanel(showsEmptyState: true)` only. `⌃⌘W` toggles `.widgets` closed/opens it.

Closing the popover resets the mode to `.full`, clears the auto-opened flag, and resets notification presentation. It does not directly clear widget focus: closing an auto-opened `.widgets` popover clears the pending focus request first, and the carousel otherwise consumes and clears a request when applied or when the active set empties. `ShortcutAction` now has seven actions; `.widgets` defaults to `⌃⌘W`, title `Widgets`, subtitle `Show active widgets and notices`.

### 6. Removed stack and headless sync

Deleted the old floating UI:

- `App/Components/AppNoticeBanner.swift`
- `App/Notify/CallPillPanel.swift`, `CallPillShowcase.swift`, `CallPillView.swift`
- `App/Notify/MenuBarPillPlacement.swift`
- `App/Notify/TransferPillPanel.swift`, `TransferPillShowcase.swift`, `TransferPillView.swift`

Status-drop callbacks and beam-hint code were removed from `StatusDropView`; old `--snapshot-pill` / `--snapshot-transfer` flags are gone. `--snapshot-live-activity` and `LiveActivityShowcase.swift` remain.

Headless rclone sync no longer morphs `DeviceStorageCard`. `ActivityWidget` id `headlessSync` is active when GATT is connected, storage is headless, and `storageSyncActive || storageSyncDone`; it auto-opens `.widgets`. `recordStorageSync` still waits the headless settle interval (default 5 s quiet) before marking Done, then clears the widget 10 s later.

## Alternatives considered

- **Keep separate pill/banner/view stacks and add widgets beside them:** Rejected. Every new transient state would add another floating panel and duplicate placement, hover, TTL, and accessibility behaviour.
- **Feed the carousel from per-surface bindings instead of one descriptor list:** Rejected. A single cheap `isActive` predicate list gives one observation point and one edge watcher for auto-open/close without allocating view trees.
- **Auto-open the full popover instead of `.widgets`:** Rejected. The full popover includes the device shade/notifications and steals more space than a transient call/transfer needs; `.widgets` is the dedicated surface and can be toggled directly with `⌃⌘W`.
- **Fall back to pills or widgets when Live Activities are refused/hidden:** Rejected. It caused duplicate UIs and resurrected activity cards against the user's choice; the toggle is the explicit switch back to widgets.
- **Keep morphing `DeviceStorageCard` for headless sync:** Rejected. Headless sync is an activity like transfers and now shares the widget carousel, TTL/hover behaviour, and auto-open path.

## Consequences

- One owner for transient call/transfer/sync/media/notice UI; future widgets append to `ActivityWidget.all`.
- Seven configurable global shortcuts, including `⌃⌘W` for widgets.
- ADR-008's floating transfer pill UI is superseded; its transport, slot, fast-path, and action contract remain current.
- On macOS 27.3+ with Live Activities on, disabled system Live Activities end the current activity with no fallback while disabled, and refused starts or user-hidden activities intentionally show no fallback card for that feature instance; the Settings toggle is the route back to widgets.
- Headless sync progress/result is visible only in the `headlessSync` widget, not in the storage card.
