package in.sj010.adbble.service;

import in.sj010.adbble.ble.BleClipboardServer;
import in.sj010.adbble.clipboard.ClipItem;
import in.sj010.adbble.clipboard.ClipboardSyncActivity;

import android.content.Context;
import android.content.Intent;
import android.provider.Settings;
import android.util.Log;

/** Owns manual tile/share clipboard paths and plain clipboard history edits. */
final class ClipboardManual {
    private final ClipboardController c;

    ClipboardManual(ClipboardController c) {
        this.c = c;
    }

    /** At most one hint per 10 minutes, on the card that is already showing. */
    private void noteManualClipSyncHint() {
        long now = System.currentTimeMillis();
        if (now - c.lastClipHintAt < 10 * 60 * 1000L) return;
        c.lastClipHintAt = now;
        c.clipSyncHint = "sync needs Shizuku or overlay";
        c.notifications.refreshSilentNotification();
    }

    boolean startClipSyncActivity(Intent intent, String failReason) {
        if (!Settings.canDrawOverlays(c.context)) {
            Log.i(AdbBleService.TAG, failReason + ": no Shizuku and no overlay permission");
            noteManualClipSyncHint();
            return false;
        }
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_NO_ANIMATION);
        try {
            c.context.startActivity(intent);
            return true;
        } catch (Throwable t) {
            Log.w(AdbBleService.TAG, "Failed launching clipboard activity", t);
            return false;
        }
    }

    void clearManualClipSyncHint() {
        if (c.clipSyncHint == null) return;
        c.clipSyncHint = null;
        c.notifications.refreshSilentNotification();
    }

    ClipItem recordClipInHistory(String text, int origin) {
        String clean = text != null ? text.trim() : "";
        if (clean.isEmpty()) return null;
        ClipItem item = c.history().pushText(clean, origin, null);
        clearManualClipSyncHint();
        return item;
    }

    /** Manual door (tile or share sheet): push this text over the existing CB01 notify. */
    boolean pushClipToMac(String text, int origin) {
        if (!c.link.isMacConnected()) return false;
        String clean = text != null ? text.trim() : "";
        if (clean.isEmpty()) return false;
        ClipItem item = recordClipInHistory(clean, origin);
        if (item == null) {
            ClipItem latest = c.history().getLatest();
            if (latest != null && clean.equals(latest.textBody)) item = latest;
        }
        if (item == null) return false;
        BleClipboardServer ble = c.ble();
        if (ble == null || !ble.hasClipSubscribers()) return false;
        c.pendingOfflineClip = null;
        c.pendingOfflineClipItem = null;
        c.offlineClipGuardUntilMs = 0L;
        ble.notifyNewClip(item);
        return true;
    }

    /** Records an offline manual clip as history top so the Mac receives it on reconnect. */
    void queueOfflineClip(String text, int origin) {
        String clean = text != null ? text.trim() : "";
        if (clean.isEmpty()) return;
        if (c.link.isMacConnected()) {
            pushClipToMac(clean, origin);
            return;
        }
        ClipItem item = c.history().pushText(clean, origin, null);
        c.pendingOfflineClip = clean;
        c.pendingOfflineClipItem = item;
        c.pendingOfflineClipOrigin = origin;
        c.offlineClipGuardUntilMs = 0L;
        clearManualClipSyncHint();
        Log.i(AdbBleService.TAG, "Queued offline clip for Mac (" + clean.length() + " chars)");
    }

    /** Queues a manual (tile/share) clip while offline, starting the service if needed. */
    static void queueOfflineClip(Context context, String text, int origin) {
        String clean = text != null ? text.trim() : "";
        if (clean.isEmpty()) return;
        AdbBleService service = AdbBleService.getInstance();
        if (service != null) {
            service.clipboardController().manual.queueOfflineClip(clean, origin);
            return;
        }
        ClipboardController.sPendingOfflineClip = clean;
        ClipboardController.sPendingOfflineClipOrigin = origin;
        Intent intent = new Intent(context, AdbBleService.class);
        context.startForegroundService(intent);
    }

    /** Re-launches a clipboard activity intent if it arrived while a singleInstance was finishing. */
    static void relaunchClipSyncActivity(Context context, Intent intent) {
        if (context == null || intent == null) return;
        Intent retry = new Intent(intent)
                .setClass(context, ClipboardSyncActivity.class)
                .putExtra(ClipboardSyncActivity.EXTRA_RELAUNCHED, true)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_NO_ANIMATION);
        AdbBleService service = AdbBleService.getInstance();
        if (service != null) {
            service.mainHandler().postDelayed(() -> {
                try {
                    service.startActivity(retry);
                } catch (Throwable t) {
                    Log.w(AdbBleService.TAG, "Failed relaunching clipboard activity", t);
                }
            }, 50L);
        } else {
            try {
                context.startActivity(retry);
            } catch (Throwable ignored) {}
        }
    }
}
