package in.sj010.adbble.service;

import in.sj010.adbble.FileOps;

import in.sj010.adbble.IdlePool;
import in.sj010.adbble.R;
import in.sj010.adbble.adb.AdbWifi;
import in.sj010.adbble.adb.ShizukuShell;
import in.sj010.adbble.ble.BleAdbServer;
import in.sj010.adbble.ble.BleAdbSettings;
import in.sj010.adbble.ble.BleClipboardServer;
import in.sj010.adbble.clipboard.ClipItem;
import in.sj010.adbble.clipboard.ClipboardEchoGuard;
import in.sj010.adbble.clipboard.ClipboardHistory;
import in.sj010.adbble.clipboard.ClipboardMonitor;
import in.sj010.adbble.clipboard.ClipboardSyncActivity;
import in.sj010.adbble.notify.AdbPortNotifications;
import in.sj010.adbble.notify.HandoverNotifications;
import in.sj010.adbble.notify.MacMediaNotifier;
import in.sj010.adbble.notify.NotificationForwarder;
import in.sj010.adbble.protocol.CborCodec;
import in.sj010.adbble.transfer.AssetStore;
import in.sj010.adbble.transfer.ClipImageServer;
import in.sj010.adbble.transfer.FsServer;
import in.sj010.adbble.transfer.HttpAuth;
import in.sj010.adbble.transfer.L2capAssetServer;
import in.sj010.adbble.transfer.ShareStore;
import in.sj010.adbble.transfer.TransferRoutes;
import in.sj010.adbble.usage.UsageTracker;

import android.app.AlarmManager;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothDevice;
import android.content.BroadcastReceiver;
import android.content.ClipData;
import android.media.AudioManager;
import android.view.KeyEvent;
import android.content.ClipboardManager;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.PackageManager;
import android.content.pm.ServiceInfo;
import android.database.ContentObserver;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkRequest;
import android.net.Uri;
import android.os.Binder;
import android.os.Build;
import android.os.Environment;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.os.SystemClock;
import android.provider.Settings;
import android.util.Log;
import android.widget.Toast;

import java.io.File;
import java.io.InputStream;
import java.util.ArrayList;
import java.util.List;
import java.util.Set;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.atomic.AtomicLong;

import moe.shizuku.server.IRemoteProcess;
import moe.shizuku.server.IShizukuService;
import rikka.shizuku.Shizuku;

/**
 * Background foreground service managing ADB wireless port detection,
 * BLE beacon bursts, and bidirectional BLE clipboard synchronization.
 *
 * Runs silently with MIN priority notification (hidden from shade on modern Android).
 * Observes Global Settings (`adb_wifi_enabled`) and queries open TCP sockets via Shizuku
 * to extract the active ADB pairing/connection port.
 */
abstract class AdbBleServiceClipRoutes extends AdbBleServiceAdbCommands {
    /** Clipboard text/history paths, shared so HTTP and L2CAP answer identically. */
    void registerClipboardRoutes() {
        transferRoutes.route("GET", "/clip/history", (req, res) -> {
            if (clipboardHistory == null) {
                res.send(404, "Not Found", "text/plain",
                        "Not Found\n".getBytes(java.nio.charset.StandardCharsets.UTF_8));
                return;
            }
            long sinceSeq = parseLongQuery(req, "sinceSeq", 0L);
            long sinceTs = parseLongQuery(req, "sinceTs", 0L);
            long limitRaw = parseLongQuery(req, "limit", 100L);
            int limit = (int) Math.max(0L, Math.min(200L, limitRaw));
            long beforeTs = parseLongQuery(req, "beforeTs", Long.MAX_VALUE);
            long beforeSeq = parseLongQuery(req, "beforeSeq", Long.MAX_VALUE);
            byte[] body = clipboardHistory.getPageCbor(
                    sinceSeq, sinceTs, limit, beforeTs, beforeSeq);
            res.send(200, "OK", "application/cbor", body);
        });
        transferRoutes.route("GET", "/clip/latest", (req, res) -> {
            byte[] body = clipboardHistory != null
                    ? clipboardHistory.getLatestEnvelope() : new byte[16];
            res.send(200, "OK", "application/octet-stream", body);
        });
        transferRoutes.route("GET", "/notif/active", (req, res) -> {
            NotificationForwarder nf = NotificationForwarder.getInstance();
            byte[] body = nf != null
                    ? nf.snapshotNonAllowedActiveCbor(usageTracker)
                    : CborCodec.encode(java.util.Collections.emptyList());
            res.send(200, "OK", "application/cbor", body);
        });
    }
    /**
     * Same-app fallback for Android -> Mac: when the user copies a YouTube
     * watch/youtu.be URL while a YouTube app session is active, attach `?t=Ns`
     * to the outgoing copy only (phone clipboard stays untouched).
     */
    ClipItem maybeStampYouTubeLink(ClipItem item) {
        if (item == null || item.textBody == null) return item;
        String text = item.textBody.trim();
        if (!HandoverNotifications.isLink(text)) return item;
        NotificationForwarder nf = NotificationForwarder.getInstance();
        long posSec = nf != null ? nf.getYouTubePlaybackPosSec() : 0;
        if (posSec <= 5) return item;
        try {
            android.net.Uri uri = android.net.Uri.parse(text);
            String host = uri.getHost() != null ? uri.getHost().toLowerCase(java.util.Locale.US) : "";
            String path = uri.getPath() != null ? uri.getPath() : "";
            boolean isYt = "youtu.be".equals(host) || (host.contains("youtube.com") && path.startsWith("/watch"));
            if (!isYt) return item;
            android.net.Uri.Builder b = uri.buildUpon().clearQuery();
            for (String key : uri.getQueryParameterNames()) {
                if ("t".equals(key)) continue;
                for (String val : uri.getQueryParameters(key)) {
                    b.appendQueryParameter(key, val);
                }
            }
            b.appendQueryParameter("t", posSec + "s");
            String stamped = b.build().toString();
            return new ClipItem(
                    item.seq, item.dedupeKey, item.kind, item.contentSubtype, item.origin,
                    item.firstCopiedAtMs, item.lastCopiedAtMs, item.copyCount, stamped,
                    item.previewText, item.mimeType, item.byteSize, item.fileName,
                    item.displayName, item.width, item.height, item.sourceApp,
                    item.isSensitive, item.isPinned);
        } catch (RuntimeException e) {
            return item;
        }
    }
    void openImageWriteReader(File imageFile, String mimeType) {
        if (imageFile == null || !imageFile.exists()) return;
        Intent intent = new Intent(this, ClipboardSyncActivity.class)
                .putExtra(ClipboardSyncActivity.EXTRA_SOURCE, ClipboardSyncActivity.SOURCE_PUSH_IMAGE)
                .putExtra(ClipboardSyncActivity.EXTRA_PUSH_IMAGE_NAME, imageFile.getName())
                .putExtra(ClipboardSyncActivity.EXTRA_PUSH_IMAGE_MIME, mimeType);
        if (startClipSyncActivity(intent, "Mac image clip not applied")) {
            Log.i(TAG, "Mac image handed to the focus reader");
        }
    }
    void processManualImage(InputStream openedStream, Uri uri, String mimeType, boolean isShare) {
        try {
            ioExecutor.execute(() -> {
                if (clipboardMonitor == null) {
                    closeQuietly(openedStream);
                    return;
                }
                String effectiveMime = (mimeType != null && mimeType.startsWith("image/")) ? mimeType : "image/png";
                ClipboardMonitor.StagedImage staged = clipboardMonitor.stageImageInput(openedStream, uri, effectiveMime);
                if (staged == null) {
                    showToast("Could not read image");
                    return;
                }
                if (!isShare && ClipboardEchoGuard.get().consumeShaEcho(staged.sha256)) {
                    //noinspection ResultOfMethodCallIgnored
                    FileOps.delete(staged.file);
                    return;
                }
                if (!isShare && isMacConnected && !clipboardMonitor.isSyncClipboardImagesEnabled()) {
                    //noinspection ResultOfMethodCallIgnored
                    FileOps.delete(staged.file);
                    showToast("Enable image sync on Mac");
                    return;
                }
                int origin = isShare ? ClipItem.ORIGIN_SHARE : ClipItem.ORIGIN_TILE;
                ClipItem item = clipboardHistory.recordImage(
                        staged.file, effectiveMime, staged.sha256, origin, null, null);
                if (item == null) return;
                File canonical = ClipImageServer.contentAddressedFile(
                        this, staged.sha256, effectiveMime);
                if (isMacConnected) {
                    sendImageToMac(canonical, canonical.length(), staged.sha256, item);
                    if (isShare) {
                        showToast("Sent to Mac");
                    }
                    return;
                }
                synchronized (offlineImageLock()) {
                    pendingOfflineImage = new PendingImage(
                            canonical, canonical.length(), effectiveMime, staged.sha256, item);
                }
                showToast("Saved for Mac");
                Log.i(TAG, "Queued offline image for Mac (" + staged.sizeBytes + " bytes)");
            });
        } catch (Throwable t) {
            closeQuietly(openedStream);
        }
    }
    /** Throttled by {@link ShareStore}; just repaints the ongoing card. */
    void onShareProgress() {
        handler.post(this::refreshSilentNotification);
    }
}
