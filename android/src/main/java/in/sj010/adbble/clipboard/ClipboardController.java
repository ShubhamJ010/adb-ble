package in.sj010.adbble.clipboard;

import in.sj010.adbble.ble.BleClipboardServer;
import in.sj010.adbble.ble.LinkNotificationPresenter;
import in.sj010.adbble.notify.NotificationForwarder;
import in.sj010.adbble.protocol.CborCodec;
import in.sj010.adbble.service.AdbBleService;
import in.sj010.adbble.service.ServiceIo;
import in.sj010.adbble.transfer.ClipImageServer;
import in.sj010.adbble.transfer.TransferRoutes;
import in.sj010.adbble.usage.UsageTracker;

import android.bluetooth.BluetoothDevice;
import android.content.Context;
import android.content.SharedPreferences;

import java.io.File;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.atomic.AtomicLong;

/** Owns clipboard history, monitor, offline queues, pull requests and image transfer. */
public final class ClipboardController {
    /** Narrow dependency surface required by clipboard orchestration. */
    public interface Host {
        boolean isMacConnected();

        boolean isMacAuthorized();

        void handleClipReceived(String text);

        void installConnectionListener();

        void handleAdbCommand(byte[] payload);

        void registerShizukuHooks();

        void showToast(String message);

        void postImageNotification(File imageFile, String mimeType);

        ClipImageServer clipImageServer();

        int assetPsmOrStart();

        void sendImageServerReady(BluetoothDevice device);

        void syncImageServerState();

        UsageTracker usageTracker();
    }

    final Context context;
    final ExecutorService ioExecutor;
    final ExecutorService handoverExecutor;
    final LinkNotificationPresenter notifications;
    final Host host;

    ClipboardHistory clipboardHistory;
    ClipboardMonitor clipboardMonitor;
    BleClipboardServer bleClipboardServer;

    public final ClipboardPull pull = new ClipboardPull(this);
    public final ClipboardManual manual = new ClipboardManual(this);
    public final ClipboardImageTransfer images = new ClipboardImageTransfer(this);

    /** Explicit manual (tile/share) clip waiting for the Mac to come online. */
    volatile String pendingOfflineClip = null;
    volatile ClipItem pendingOfflineClipItem = null;
    volatile int pendingOfflineClipOrigin = ClipItem.ORIGIN_TILE;
    volatile long offlineClipGuardUntilMs = 0L;
    final AtomicLong pullSeq = new AtomicLong();
    volatile long activePullId = 0L;
    /** Answer for a parked CB01 read; null when no Tier 2 read is in flight. */
    volatile Runnable pendingPullAnswer;
    /** One-line hint on the ongoing card when a pull had no read path. */
    volatile String clipSyncHint;
    volatile long lastClipHintAt = 0L;

    static volatile String sPendingOfflineClip = null;
    static volatile int sPendingOfflineClipOrigin = ClipItem.ORIGIN_TILE;

    public ClipboardController(Context context, ExecutorService ioExecutor,
                               ExecutorService handoverExecutor,
                               LinkNotificationPresenter notifications, Host host) {
        this.context = context;
        this.ioExecutor = ioExecutor;
        this.handoverExecutor = handoverExecutor;
        this.notifications = notifications;
        this.host = host;
    }

    public ClipboardHistory history() { return clipboardHistory; }
    public ClipboardMonitor monitor() { return clipboardMonitor; }
    public BleClipboardServer ble() { return bleClipboardServer; }
    public String clipSyncHint() { return clipSyncHint; }

    public void clearOfflineClip() {
        pendingOfflineClip = null;
        pendingOfflineClipItem = null;
        offlineClipGuardUntilMs = 0L;
    }

    public void clearOfflineGuard() {
        offlineClipGuardUntilMs = 0L;
    }

    public void setMacConnected(boolean connected) {
        if (clipboardMonitor != null) clipboardMonitor.setMacConnected(connected);
    }

    public void rehookClipboardMonitorIfNeeded() {
        if (clipboardMonitor != null && !clipboardMonitor.isPrivilegedReadReady()) {
            clipboardMonitor.hookPrivileged();
        }
    }

    public void resetPrivilegedHook() {
        if (clipboardMonitor != null) clipboardMonitor.resetPrivilegedHook();
    }

    public void ensureAppOpsPermissionAsync() {
        if (clipboardMonitor != null) clipboardMonitor.ensureAppOpsPermissionAsync();
    }

    public void initClipboardServer() {
        SharedPreferences prefs = context.getSharedPreferences(AdbBleService.SERVICE_PREFS, Context.MODE_PRIVATE);
        clipboardHistory = new ClipboardHistory(context);
        clipboardHistory.setRetentionHours(prefs.getInt(
                AdbBleService.KEY_CLIP_RETENTION_HOURS, ClipboardHistory.DEFAULT_RETENTION_HOURS));
        restoreBootOfflineClip();
        bleClipboardServer = new BleClipboardServer(context, clipboardHistory);
        bleClipboardServer.setClipReceivedListener(host::handleClipReceived);
        host.installConnectionListener();
        installServerListeners();
    }

    public void startBle() {
        if (bleClipboardServer != null) bleClipboardServer.start();
    }

    private void restoreBootOfflineClip() {
        String bootOfflineClip = sPendingOfflineClip;
        int bootOfflineOrigin = sPendingOfflineClipOrigin;
        sPendingOfflineClip = null;
        sPendingOfflineClipOrigin = ClipItem.ORIGIN_TILE;
        if (bootOfflineClip != null && !bootOfflineClip.isEmpty()) {
            pendingOfflineClipItem = clipboardHistory.pushText(bootOfflineClip, bootOfflineOrigin, null);
            pendingOfflineClip = bootOfflineClip;
            pendingOfflineClipOrigin = bootOfflineOrigin;
        }
    }

    private void installServerListeners() {
        bleClipboardServer.setAdbCommandListener(host::handleAdbCommand);
        bleClipboardServer.setAuthCheck(host::isMacAuthorized);
        bleClipboardServer.setResponseExecutor(ioExecutor);
        bleClipboardServer.setFreshClipRequestListener(pull::requestFreshClip);
        bleClipboardServer.setFreshClipTimeoutListener(pull::clearFreshClipRequest);
        bleClipboardServer.setClipSubscriptionListener(device -> images.flushPendingOfflineClip());
        bleClipboardServer.setImageSubscriptionListener(device -> ServiceIo.runOnIo(ioExecutor, () -> {
            host.sendImageServerReady(device);
            images.flushPendingOfflineImage();
        }));
        bleClipboardServer.setImagePushRequestedListener(device ->
                ServiceIo.runOnIo(ioExecutor, () -> host.sendImageServerReady(device)));
        bleClipboardServer.setScreenshotSyncToggleListener(this::handleScreenshotSyncToggle);
        bleClipboardServer.setClipboardImageSyncToggleListener(this::handleClipboardImageSyncToggle);
    }

    public void initClipboardMonitor() {
        ClipImageServer imageServer = host.clipImageServer();
        if (imageServer != null) {
            imageServer.setOnImageReceivedListener((imageFile, mimeType, sha256) -> {
                if (clipboardMonitor != null) {
                    clipboardMonitor.setLastPushedFromMacSha256(sha256);
                    clipboardMonitor.setClipboardImage(imageFile, mimeType,
                            () -> pull.openImageWriteReader(imageFile, mimeType));
                }
                host.postImageNotification(imageFile, mimeType);
            });
        }
        clipboardMonitor = new ClipboardMonitor(context, clipboardHistory);
        clipboardMonitor.setListener(item -> {
            // A fresh Shizuku copy supersedes any earlier offline manual queue.
            pendingOfflineClip = null;
            pendingOfflineClipItem = null;
            offlineClipGuardUntilMs = 0L;
            if (bleClipboardServer != null) {
                bleClipboardServer.notifyNewClip(pull.maybeStampYouTubeLink(item));
            }
        });
        clipboardMonitor.setImageListener((imageFile, sizeBytes, mimeType, sha256, origin, displayName) -> {
            ClipItem item = clipboardHistory.recordImage(
                    imageFile, mimeType, sha256, origin, displayName, null);
            if (item == null) return;
            File canonical = ClipImageServer.contentAddressedFile(context, sha256, mimeType);
            images.sendImageToMac(canonical, canonical.length(), sha256, item);
        });
        clipboardMonitor.setMacConnected(host.isMacConnected());
        clipboardMonitor.start();
        host.registerShizukuHooks();
        host.syncImageServerState();
        ClipboardImageTransfer.PendingRawImage bootImage = ClipboardImageTransfer.takePendingImageRequest();
        if (bootImage != null) {
            images.processManualImage(bootImage.openedStream, bootImage.uri, bootImage.mimeType, bootImage.isShare);
        }
    }

    void handleScreenshotSyncToggle(boolean enabled) {
        if (clipboardMonitor != null) {
            clipboardMonitor.setAutoSyncScreenshots(enabled);
            host.syncImageServerState();
        }
    }

    void handleClipboardImageSyncToggle(boolean enabled) {
        if (clipboardMonitor != null) {
            clipboardMonitor.setSyncClipboardImages(enabled);
            host.syncImageServerState();
            if (enabled) {
                ServiceIo.runOnIo(ioExecutor, images::flushPendingOfflineImage);
            }
        }
    }

    /** Clipboard text/history paths, shared so HTTP and L2CAP answer identically. */
    public void registerClipboardRoutes(TransferRoutes transferRoutes) {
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
            byte[] body = clipboardHistory.getPageCbor(sinceSeq, sinceTs, limit, beforeTs, beforeSeq);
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
                    ? nf.snapshotNonAllowedActiveCbor(host.usageTracker())
                    : CborCodec.encode(java.util.Collections.emptyList());
            res.send(200, "OK", "application/cbor", body);
        });
    }

    private static long parseLongQuery(TransferRoutes.Request req, String name, long fallback) {
        String raw = req.query(name);
        if (raw == null || raw.isEmpty()) return fallback;
        try {
            return Long.parseLong(raw);
        } catch (NumberFormatException e) {
            return fallback;
        }
    }

    public void clearHistoryAsync() {
        ClipboardHistory history = clipboardHistory;
        if (history == null) return;
        handoverExecutor.execute(history::clearAll);
    }

    public void stop() {
        if (clipboardMonitor != null) clipboardMonitor.stop();
        if (bleClipboardServer != null) bleClipboardServer.stop();
    }
}
