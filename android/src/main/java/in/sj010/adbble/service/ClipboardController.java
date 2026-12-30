package in.sj010.adbble.service;

import in.sj010.adbble.ble.BleClipboardServer;
import in.sj010.adbble.clipboard.ClipItem;
import in.sj010.adbble.clipboard.ClipboardHistory;
import in.sj010.adbble.clipboard.ClipboardMonitor;
import in.sj010.adbble.notify.NotificationForwarder;
import in.sj010.adbble.protocol.CborCodec;
import in.sj010.adbble.transfer.ClipImageServer;
import in.sj010.adbble.transfer.TransferRoutes;

import android.content.Context;
import android.content.SharedPreferences;

import java.util.concurrent.ExecutorService;
import java.util.concurrent.atomic.AtomicLong;

/** Owns clipboard history, monitor, offline queues, pull requests and image transfer. */
final class ClipboardController {
    final Context context;
    final ExecutorService ioExecutor;
    final ExecutorService handoverExecutor;
    final LinkNotificationPresenter notifications;

    LinkController link;
    TransferController transfer;
    EndpointController endpoint;
    TelemetryController telemetry;
    SystemController system;

    ClipboardHistory clipboardHistory;
    ClipboardMonitor clipboardMonitor;
    BleClipboardServer bleClipboardServer;

    final ClipboardPull pull = new ClipboardPull(this);
    final ClipboardManual manual = new ClipboardManual(this);
    final ClipboardImageTransfer images = new ClipboardImageTransfer(this);

    /** Explicit manual (tile/share) clip waiting for the Mac to come online. */
    volatile String pendingOfflineClip = null;
    volatile ClipItem pendingOfflineClipItem = null;
    volatile int pendingOfflineClipOrigin = ClipItem.ORIGIN_TILE;
    volatile long offlineClipGuardUntilMs = 0L;
    final Object offlineImageLock = new Object();
    ClipboardImageTransfer.PendingImage pendingOfflineImage = null;
    final AtomicLong pullSeq = new AtomicLong();
    volatile long activePullId = 0L;
    /** Answer for a parked CB01 read; null when no Tier 2 read is in flight. */
    volatile Runnable pendingPullAnswer;
    /** One-line hint on the ongoing card when a pull had no read path. */
    volatile String clipSyncHint;
    volatile long lastClipHintAt = 0L;

    static volatile String sPendingOfflineClip = null;
    static volatile int sPendingOfflineClipOrigin = ClipItem.ORIGIN_TILE;
    static final Object sPendingImageLock = new Object();
    static ClipboardImageTransfer.PendingRawImage sPendingImageRequest = null;

    ClipboardController(Context context, ExecutorService ioExecutor,
                        ExecutorService handoverExecutor, LinkNotificationPresenter notifications) {
        this.context = context;
        this.ioExecutor = ioExecutor;
        this.handoverExecutor = handoverExecutor;
        this.notifications = notifications;
    }

    void bind(LinkController link, TransferController transfer, EndpointController endpoint,
              TelemetryController telemetry, SystemController system) {
        this.link = link;
        this.transfer = transfer;
        this.endpoint = endpoint;
        this.telemetry = telemetry;
        this.system = system;
    }

    ClipboardHistory history() { return clipboardHistory; }
    ClipboardMonitor monitor() { return clipboardMonitor; }
    BleClipboardServer ble() { return bleClipboardServer; }
    String clipSyncHint() { return clipSyncHint; }

    void clearOfflineClip() {
        pendingOfflineClip = null;
        pendingOfflineClipItem = null;
        offlineClipGuardUntilMs = 0L;
    }

    void clearOfflineGuard() {
        offlineClipGuardUntilMs = 0L;
    }

    void setMacConnected(boolean connected) {
        if (clipboardMonitor != null) clipboardMonitor.setMacConnected(connected);
    }

    void rehookClipboardMonitorIfNeeded() {
        if (clipboardMonitor != null && !clipboardMonitor.isPrivilegedReadReady()) {
            clipboardMonitor.hookPrivileged();
        }
    }

    void resetPrivilegedHook() {
        if (clipboardMonitor != null) clipboardMonitor.resetPrivilegedHook();
    }

    void ensureAppOpsPermissionAsync() {
        if (clipboardMonitor != null) clipboardMonitor.ensureAppOpsPermissionAsync();
    }

    void initClipboardServer() {
        SharedPreferences prefs = context.getSharedPreferences(AdbBleService.SERVICE_PREFS, Context.MODE_PRIVATE);
        link.pairing.loadPairToken(prefs);
        clipboardHistory = new ClipboardHistory(context);
        clipboardHistory.setRetentionHours(prefs.getInt(
                AdbBleService.KEY_CLIP_RETENTION_HOURS, ClipboardHistory.DEFAULT_RETENTION_HOURS));
        restoreBootOfflineClip();
        bleClipboardServer = new BleClipboardServer(context, clipboardHistory);
        bleClipboardServer.setClipReceivedListener(link.handover::handleClipReceived);
        link.installConnectionListener();
        installServerListeners();
    }

    void startBle() {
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
        bleClipboardServer.setAdbCommandListener(endpoint::handleAdbCommandFromMac);
        bleClipboardServer.setAuthCheck(link.pairing::isMacAuthorized);
        bleClipboardServer.setResponseExecutor(ioExecutor);
        bleClipboardServer.setFreshClipRequestListener(pull::requestFreshClip);
        bleClipboardServer.setFreshClipTimeoutListener(pull::clearFreshClipRequest);
        bleClipboardServer.setClipSubscriptionListener(device -> images.flushPendingOfflineClip());
        bleClipboardServer.setImageSubscriptionListener(device -> ServiceIo.runOnIo(ioExecutor, () -> {
            transfer.servers.sendImageServerReady(device);
            images.flushPendingOfflineImage();
        }));
        bleClipboardServer.setImagePushRequestedListener(device ->
                ServiceIo.runOnIo(ioExecutor, () -> transfer.servers.sendImageServerReady(device)));
        bleClipboardServer.setScreenshotSyncToggleListener(this::handleScreenshotSyncToggle);
        bleClipboardServer.setClipboardImageSyncToggleListener(this::handleClipboardImageSyncToggle);
    }

    void initClipboardMonitor() {
        transfer.servers.clipImageServer().setOnImageReceivedListener((imageFile, mimeType, sha256) -> {
            if (clipboardMonitor != null) {
                clipboardMonitor.setLastPushedFromMacSha256(sha256);
                clipboardMonitor.setClipboardImage(imageFile, mimeType,
                        () -> pull.openImageWriteReader(imageFile, mimeType));
            }
            system.postImageNotification(imageFile, mimeType);
        });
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
            java.io.File canonical = ClipImageServer.contentAddressedFile(context, sha256, mimeType);
            images.sendImageToMac(canonical, canonical.length(), sha256, item);
        });
        clipboardMonitor.setMacConnected(link.isMacConnected());
        clipboardMonitor.start();
        system.registerShizukuListeners();
        transfer.servers.syncImageServerState();
        ClipboardImageTransfer.PendingRawImage bootImage = ClipboardImageTransfer.takePendingImageRequest();
        if (bootImage != null) {
            images.processManualImage(bootImage.openedStream, bootImage.uri, bootImage.mimeType, bootImage.isShare);
        }
    }

    void handleScreenshotSyncToggle(boolean enabled) {
        if (clipboardMonitor != null) {
            clipboardMonitor.setAutoSyncScreenshots(enabled);
            transfer.servers.syncImageServerState();
        }
    }

    void handleClipboardImageSyncToggle(boolean enabled) {
        if (clipboardMonitor != null) {
            clipboardMonitor.setSyncClipboardImages(enabled);
            transfer.servers.syncImageServerState();
            if (enabled) {
                ServiceIo.runOnIo(ioExecutor, images::flushPendingOfflineImage);
            }
        }
    }

    /** Clipboard text/history paths, shared so HTTP and L2CAP answer identically. */
    void registerClipboardRoutes(TransferRoutes transferRoutes) {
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
                    ? nf.snapshotNonAllowedActiveCbor(telemetry.usageTracker())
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

    void clearHistoryAsync() {
        ClipboardHistory history = clipboardHistory;
        if (history == null) return;
        handoverExecutor.execute(history::clearAll);
    }

    void stop() {
        if (clipboardMonitor != null) clipboardMonitor.stop();
        if (bleClipboardServer != null) bleClipboardServer.stop();
    }
}
