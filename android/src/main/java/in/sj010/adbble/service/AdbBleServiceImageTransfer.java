package in.sj010.adbble.service;

import in.sj010.adbble.clipboard.ClipItem;
import in.sj010.adbble.notify.NotificationForwarder;
import in.sj010.adbble.transfer.ClipImageServer;

import android.content.Intent;
import android.os.SystemClock;
import android.provider.Settings;
import android.util.Log;

import java.io.File;

import rikka.shizuku.Shizuku;

abstract class AdbBleServiceImageTransfer extends AdbBleServiceNotificationDispatch {
    static byte[] hexToBytes(String hex) {
        if (hex == null || hex.length() % 2 != 0) return null;
        byte[] out = new byte[hex.length() / 2];
        for (int i = 0; i < out.length; i++) {
            int hi = Character.digit(hex.charAt(i * 2), 16);
            int lo = Character.digit(hex.charAt(i * 2 + 1), 16);
            if (hi < 0 || lo < 0) return null;
            out[i] = (byte) ((hi << 4) | lo);
        }
        return out;
    }
    void sendImageToMac(File imageFile, long sizeBytes, String sha256,
                                ClipItem item) {
        if (!isMacConnected || clipImageServer == null || bleClipboardServer == null) return;
        if (imageFile == null || !imageFile.exists() || item == null) return;
        int port = clipImageServer.isRunning() ? clipImageServer.getPort() : clipImageServer.start();
        int psm = l2capAssetServer != null
                ? (l2capAssetServer.getPsm() > 0 ? l2capAssetServer.getPsm() : l2capAssetServer.start())
                : 0;
        byte[] shaBytes = ClipImageServer.hexToBytes(sha256);
        bleClipboardServer.notifyImageAvailable(
                port, (int) sizeBytes, shaBytes, psm, item.seq, item.lastCopiedAtMs);
    }
    void flushPendingOfflineImage() {
        PendingImage pending;
        synchronized (offlineImageLock()) {
            pending = pendingOfflineImage;
            if (pending == null || !isMacConnected || bleClipboardServer == null) return;
            if (!bleClipboardServer.hasImageSubscribers()) return;
            if (clipboardMonitor != null && !clipboardMonitor.isSyncClipboardImagesEnabled()) return;
            pendingOfflineImage = null;
        }
        if (pending.file == null || !pending.file.exists() || pending.item == null) return;
        sendImageToMac(pending.file, pending.sizeBytes, pending.sha256, pending.item);
        Log.i(TAG, "Delivered queued offline image on Mac subscribe (" + pending.sizeBytes + " bytes)");
    }
    void applyForwardingGate(boolean listenerConnected) {
        NotificationForwarder nf = NotificationForwarder.getInstance();
        if (nf != null) {
            nf.setForwardingEnabled(notifForwardingRequested && isMacConnected && listenerConnected);
        }
    }
    void flushPendingOfflineClip() {
        String pending = pendingOfflineClip;
        if (pending == null || !isMacConnected || bleClipboardServer == null) return;
        if (!bleClipboardServer.hasClipSubscribers()) return;
        pendingOfflineClip = null;
        ClipItem item = pendingOfflineClipItem;
        pendingOfflineClipItem = null;
        // Briefly guard reconnect CB01 pulls so Tier 2 does not replace a
        // Share/Tile clip with whatever happens to sit on the system clipboard.
        offlineClipGuardUntilMs = SystemClock.elapsedRealtime() + 2_500L;
        if (item == null) item = clipboardHistory.pushText(pending, pendingOfflineClipOrigin, null);
        if (item != null) bleClipboardServer.notifyNewClip(item);
        Log.i(TAG, "Delivered queued offline clip on Mac subscribe (" + pending.length() + " chars)");
    }
    /** At most one hint per 10 minutes, on the card that is already showing. */
    void noteManualClipSyncHint() {
        long now = System.currentTimeMillis();
        if (now - lastClipHintAt < 10 * 60 * 1000L) return;
        lastClipHintAt = now;
        clipSyncHint = "sync needs Shizuku or overlay";
        refreshSilentNotification();
    }
    boolean startClipSyncActivity(Intent intent, String failReason) {
        if (!Settings.canDrawOverlays(this)) {
            Log.i(TAG, failReason + ": no Shizuku and no overlay permission");
            noteManualClipSyncHint();
            return false;
        }
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_NO_ANIMATION);
        try {
            startActivity(intent);
            return true;
        } catch (Throwable t) {
            Log.w(TAG, "Failed launching clipboard activity", t);
            return false;
        }
    }
}
