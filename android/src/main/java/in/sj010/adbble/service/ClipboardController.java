package in.sj010.adbble.service;

import in.sj010.adbble.FileOps;
import in.sj010.adbble.ble.BleClipboardServer;
import in.sj010.adbble.clipboard.ClipItem;
import in.sj010.adbble.clipboard.ClipboardEchoGuard;
import in.sj010.adbble.clipboard.ClipboardHistory;
import in.sj010.adbble.clipboard.ClipboardMonitor;
import in.sj010.adbble.clipboard.ClipboardSyncActivity;
import in.sj010.adbble.notify.HandoverNotifications;
import in.sj010.adbble.notify.NotificationForwarder;
import in.sj010.adbble.protocol.CborCodec;
import in.sj010.adbble.transfer.ClipImageServer;
import in.sj010.adbble.transfer.ShareStore;
import in.sj010.adbble.transfer.TransferRoutes;

import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.net.Uri;
import android.os.Handler;
import android.os.SystemClock;
import android.provider.Settings;
import android.util.Log;

import java.io.File;
import java.io.InputStream;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.atomic.AtomicLong;

/** Owns clipboard history, monitor, offline queues, pull requests and image transfer. */
final class ClipboardController {
    private final Context context;
    private final Handler handler;
    private final ExecutorService ioExecutor;
    private final ExecutorService handoverExecutor;
    private final LinkNotificationPresenter notifications;

    private LinkController link;
    private TransferController transfer;
    private EndpointController endpoint;
    private TelemetryController telemetry;
    private SystemController system;

    private ClipboardHistory clipboardHistory;
    private ClipboardMonitor clipboardMonitor;
    private BleClipboardServer bleClipboardServer;

    /** Explicit manual (tile/share) clip waiting for the Mac to come online. */
    volatile String pendingOfflineClip = null;
    volatile ClipItem pendingOfflineClipItem = null;
    volatile int pendingOfflineClipOrigin = ClipItem.ORIGIN_TILE;
    volatile long offlineClipGuardUntilMs = 0L;
    private final Object offlineImageLock = new Object();
    PendingImage pendingOfflineImage = null;
    final AtomicLong pullSeq = new AtomicLong();
    volatile long activePullId = 0L;
    /** Answer for a parked CB01 read; null when no Tier 2 read is in flight. */
    volatile Runnable pendingPullAnswer;
    /** One-line hint on the ongoing card when a pull had no read path. */
    volatile String clipSyncHint;
    volatile long lastClipHintAt = 0L;

    static volatile String sPendingOfflineClip = null;
    static volatile int sPendingOfflineClipOrigin = ClipItem.ORIGIN_TILE;
    private static final Object sPendingImageLock = new Object();
    static PendingRawImage sPendingImageRequest = null;

    ClipboardController(Context context, Handler handler, ExecutorService ioExecutor,
                        ExecutorService handoverExecutor, LinkNotificationPresenter notifications) {
        this.context = context;
        this.handler = handler;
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

    static void closeQuietly(InputStream is) {
        if (is == null) return;
        try {
            is.close();
        } catch (Throwable ignored) {
        }
    }

    static PendingRawImage takePendingImageRequest() {
        synchronized (sPendingImageLock) {
            PendingRawImage req = sPendingImageRequest;
            sPendingImageRequest = null;
            return req;
        }
    }

    static void queuePendingImageRequest(PendingRawImage request) {
        synchronized (sPendingImageLock) {
            if (sPendingImageRequest != null) {
                closeQuietly(sPendingImageRequest.openedStream);
            }
            sPendingImageRequest = request;
        }
    }

    static void clearPendingImageRequest() {
        synchronized (sPendingImageLock) {
            if (sPendingImageRequest != null) {
                closeQuietly(sPendingImageRequest.openedStream);
                sPendingImageRequest = null;
            }
        }
    }

    static final class PendingImage {
        final File file;
        final long sizeBytes;
        final String mimeType;
        final String sha256;
        final ClipItem item;

        PendingImage(File file, long sizeBytes, String mimeType, String sha256, ClipItem item) {
            this.file = file;
            this.sizeBytes = sizeBytes;
            this.mimeType = mimeType;
            this.sha256 = sha256;
            this.item = item;
        }
    }

    static final class PendingRawImage {
        final InputStream openedStream;
        final Uri uri;
        final String mimeType;
        final boolean isShare;

        PendingRawImage(InputStream openedStream, Uri uri, String mimeType, boolean isShare) {
            this.openedStream = openedStream;
            this.uri = uri;
            this.mimeType = mimeType;
            this.isShare = isShare;
        }
    }

    void initClipboardServer() {
        SharedPreferences prefs = context.getSharedPreferences(AdbBleService.SERVICE_PREFS, Context.MODE_PRIVATE);
        link.loadPairToken(prefs);
        clipboardHistory = new ClipboardHistory(context);
        clipboardHistory.setRetentionHours(prefs.getInt(
                AdbBleService.KEY_CLIP_RETENTION_HOURS, ClipboardHistory.DEFAULT_RETENTION_HOURS));
        restoreBootOfflineClip();
        bleClipboardServer = new BleClipboardServer(context, clipboardHistory);
        bleClipboardServer.setClipReceivedListener(link::handleClipReceived);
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
        bleClipboardServer.setAuthCheck(link::isMacAuthorized);
        bleClipboardServer.setResponseExecutor(ioExecutor);
        bleClipboardServer.setFreshClipRequestListener(this::requestFreshClip);
        bleClipboardServer.setFreshClipTimeoutListener(this::clearFreshClipRequest);
        bleClipboardServer.setClipSubscriptionListener(device -> flushPendingOfflineClip());
        bleClipboardServer.setImageSubscriptionListener(device -> ServiceIo.runOnIo(ioExecutor, () -> {
            transfer.sendImageServerReady(device);
            flushPendingOfflineImage();
        }));
        bleClipboardServer.setImagePushRequestedListener(device ->
                ServiceIo.runOnIo(ioExecutor, () -> transfer.sendImageServerReady(device)));
        bleClipboardServer.setScreenshotSyncToggleListener(this::handleScreenshotSyncToggle);
        bleClipboardServer.setClipboardImageSyncToggleListener(this::handleClipboardImageSyncToggle);
    }

    void initClipboardMonitor() {
        transfer.clipImageServer().setOnImageReceivedListener((imageFile, mimeType, sha256) -> {
            if (clipboardMonitor != null) {
                clipboardMonitor.setLastPushedFromMacSha256(sha256);
                clipboardMonitor.setClipboardImage(imageFile, mimeType,
                        () -> openImageWriteReader(imageFile, mimeType));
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
                bleClipboardServer.notifyNewClip(maybeStampYouTubeLink(item));
            }
        });
        clipboardMonitor.setImageListener((imageFile, sizeBytes, mimeType, sha256, origin, displayName) -> {
            ClipItem item = clipboardHistory.recordImage(
                    imageFile, mimeType, sha256, origin, displayName, null);
            if (item == null) return;
            File canonical = ClipImageServer.contentAddressedFile(context, sha256, mimeType);
            sendImageToMac(canonical, canonical.length(), sha256, item);
        });
        clipboardMonitor.setMacConnected(link.isMacConnected());
        clipboardMonitor.start();
        system.registerShizukuListeners();
        transfer.syncImageServerState();
        PendingRawImage bootImage = takePendingImageRequest();
        if (bootImage != null) {
            processManualImage(bootImage.openedStream, bootImage.uri, bootImage.mimeType, bootImage.isShare);
        }
    }

    void handleScreenshotSyncToggle(boolean enabled) {
        if (clipboardMonitor != null) {
            clipboardMonitor.setAutoSyncScreenshots(enabled);
            transfer.syncImageServerState();
        }
    }

    void handleClipboardImageSyncToggle(boolean enabled) {
        if (clipboardMonitor != null) {
            clipboardMonitor.setSyncClipboardImages(enabled);
            transfer.syncImageServerState();
            if (enabled) {
                ServiceIo.runOnIo(ioExecutor, this::flushPendingOfflineImage);
            }
        }
    }

    void clearFreshClipRequest() {
        activePullId = 0L;
        pendingPullAnswer = null;
    }

    boolean launchClipPull(long pullId) {
        Intent intent = new Intent(context, ClipboardSyncActivity.class)
                .putExtra(ClipboardSyncActivity.EXTRA_SOURCE, ClipboardSyncActivity.SOURCE_MAC_PULL)
                .putExtra(ClipboardSyncActivity.EXTRA_PULL_ID, pullId);
        return startClipSyncActivity(intent, "Clipboard pull skipped");
    }

    /**
     * Tier routing for a Mac pull (a CB01 read), invoked off the BLE binder
     * thread. Tier 1 synchronously refreshes Shizuku; if unhooked or its binder
     * just died, Tier 2 parks the read for the focus reader.
     */
    void requestFreshClip(Runnable onCacheRefreshed) {
        String pending = pendingOfflineClip;
        if (pending != null) {
            pendingOfflineClip = null;
            pendingOfflineClipItem = null;
            offlineClipGuardUntilMs = 0L;
            onCacheRefreshed.run();
            return;
        }
        long guardUntil = offlineClipGuardUntilMs;
        if (guardUntil > 0L) {
            if (SystemClock.elapsedRealtime() <= guardUntil) {
                onCacheRefreshed.run();
                return;
            }
            offlineClipGuardUntilMs = 0L;
        }
        if (clipboardMonitor != null && clipboardMonitor.refreshNowSync()) {
            onCacheRefreshed.run();
            return;
        }
        long pullId = pullSeq.incrementAndGet();
        activePullId = pullId;
        pendingPullAnswer = onCacheRefreshed;
        if (!launchClipPull(pullId)) {
            if (activePullId == pullId) {
                activePullId = 0L;
                pendingPullAnswer = null;
            }
            onCacheRefreshed.run();
        }
    }

    void openClipWriteReader(String text) {
        if (text == null || text.trim().isEmpty()) return;
        Intent intent = new Intent(context, ClipboardSyncActivity.class)
                .putExtra(ClipboardSyncActivity.EXTRA_SOURCE, ClipboardSyncActivity.SOURCE_PUSH)
                .putExtra(ClipboardSyncActivity.EXTRA_PUSH_TEXT, text);
        if (startClipSyncActivity(intent, "Mac clip not applied")) {
            Log.i(AdbBleService.TAG, "Mac clip handed to the focus reader");
        }
    }

    /**
     * Mac -> Android: the clip the Mac wrote. Shizuku applies it as shell; with
     * Shizuku down the focus reader writes it while it holds the window.
     */
    void applyMacClipText(String text) {
        clipboardMonitor.setClipboardText(text, () -> openClipWriteReader(text));
    }

    void openImageWriteReader(File imageFile, String mimeType) {
        if (imageFile == null || !imageFile.exists()) return;
        Intent intent = new Intent(context, ClipboardSyncActivity.class)
                .putExtra(ClipboardSyncActivity.EXTRA_SOURCE, ClipboardSyncActivity.SOURCE_PUSH_IMAGE)
                .putExtra(ClipboardSyncActivity.EXTRA_PUSH_IMAGE_NAME, imageFile.getName())
                .putExtra(ClipboardSyncActivity.EXTRA_PUSH_IMAGE_MIME, mimeType);
        if (startClipSyncActivity(intent, "Mac image clip not applied")) {
            Log.i(AdbBleService.TAG, "Mac image handed to the focus reader");
        }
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
            Uri uri = Uri.parse(text);
            String host = uri.getHost() != null ? uri.getHost().toLowerCase(java.util.Locale.US) : "";
            String path = uri.getPath() != null ? uri.getPath() : "";
            boolean isYt = "youtu.be".equals(host) || (host.contains("youtube.com") && path.startsWith("/watch"));
            if (!isYt) return item;
            Uri.Builder b = uri.buildUpon().clearQuery();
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
                    system.showToast("Could not read image");
                    return;
                }
                if (!isShare && ClipboardEchoGuard.get().consumeShaEcho(staged.sha256)) {
                    //noinspection ResultOfMethodCallIgnored
                    FileOps.delete(staged.file);
                    return;
                }
                if (!isShare && link.isMacConnected() && !clipboardMonitor.isSyncClipboardImagesEnabled()) {
                    //noinspection ResultOfMethodCallIgnored
                    FileOps.delete(staged.file);
                    system.showToast("Enable image sync on Mac");
                    return;
                }
                int origin = isShare ? ClipItem.ORIGIN_SHARE : ClipItem.ORIGIN_TILE;
                ClipItem item = clipboardHistory.recordImage(
                        staged.file, effectiveMime, staged.sha256, origin, null, null);
                if (item == null) return;
                File canonical = ClipImageServer.contentAddressedFile(context, staged.sha256, effectiveMime);
                if (link.isMacConnected()) {
                    sendImageToMac(canonical, canonical.length(), staged.sha256, item);
                    if (isShare) {
                        system.showToast("Sent to Mac");
                    }
                    return;
                }
                synchronized (offlineImageLock) {
                    pendingOfflineImage = new PendingImage(
                            canonical, canonical.length(), effectiveMime, staged.sha256, item);
                }
                system.showToast("Saved for Mac");
                Log.i(AdbBleService.TAG, "Queued offline image for Mac (" + staged.sizeBytes + " bytes)");
            });
        } catch (Throwable t) {
            closeQuietly(openedStream);
        }
    }

    void sendImageToMac(File imageFile, long sizeBytes, String sha256, ClipItem item) {
        BleClipboardServer ble = bleClipboardServer;
        ClipImageServer imageServer = transfer.clipImageServer();
        if (!link.isMacConnected() || imageServer == null || ble == null) return;
        if (imageFile == null || !imageFile.exists() || item == null) return;
        int port = imageServer.isRunning() ? imageServer.getPort() : imageServer.start();
        int psm = transfer.assetPsmOrStart();
        byte[] shaBytes = ClipImageServer.hexToBytes(sha256);
        ble.notifyImageAvailable(
                port, (int) sizeBytes, shaBytes, psm, item.seq, item.lastCopiedAtMs);
    }

    void flushPendingOfflineImage() {
        PendingImage pending;
        synchronized (offlineImageLock) {
            pending = pendingOfflineImage;
            if (pending == null || !link.isMacConnected() || bleClipboardServer == null) return;
            if (!bleClipboardServer.hasImageSubscribers()) return;
            if (clipboardMonitor != null && !clipboardMonitor.isSyncClipboardImagesEnabled()) return;
            pendingOfflineImage = null;
        }
        if (pending.file == null || !pending.file.exists() || pending.item == null) return;
        sendImageToMac(pending.file, pending.sizeBytes, pending.sha256, pending.item);
        Log.i(AdbBleService.TAG, "Delivered queued offline image on Mac subscribe (" + pending.sizeBytes + " bytes)");
    }

    void flushPendingOfflineClip() {
        String pending = pendingOfflineClip;
        if (pending == null || !link.isMacConnected() || bleClipboardServer == null) return;
        if (!bleClipboardServer.hasClipSubscribers()) return;
        pendingOfflineClip = null;
        ClipItem item = pendingOfflineClipItem;
        pendingOfflineClipItem = null;
        // Briefly guard reconnect CB01 pulls so Tier 2 does not replace a
        // Share/Tile clip with whatever happens to sit on the system clipboard.
        offlineClipGuardUntilMs = SystemClock.elapsedRealtime() + 2_500L;
        if (item == null) item = clipboardHistory.pushText(pending, pendingOfflineClipOrigin, null);
        if (item != null) bleClipboardServer.notifyNewClip(item);
        Log.i(AdbBleService.TAG, "Delivered queued offline clip on Mac subscribe (" + pending.length() + " chars)");
    }

    /** At most one hint per 10 minutes, on the card that is already showing. */
    private void noteManualClipSyncHint() {
        long now = System.currentTimeMillis();
        if (now - lastClipHintAt < 10 * 60 * 1000L) return;
        lastClipHintAt = now;
        clipSyncHint = "sync needs Shizuku or overlay";
        notifications.refreshSilentNotification();
    }

    boolean startClipSyncActivity(Intent intent, String failReason) {
        if (!Settings.canDrawOverlays(context)) {
            Log.i(AdbBleService.TAG, failReason + ": no Shizuku and no overlay permission");
            noteManualClipSyncHint();
            return false;
        }
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_NO_ANIMATION);
        try {
            context.startActivity(intent);
            return true;
        } catch (Throwable t) {
            Log.w(AdbBleService.TAG, "Failed launching clipboard activity", t);
            return false;
        }
    }

    void clearManualClipSyncHint() {
        if (clipSyncHint == null) return;
        clipSyncHint = null;
        notifications.refreshSilentNotification();
    }

    ClipItem recordClipInHistory(String text, int origin) {
        String clean = text != null ? text.trim() : "";
        if (clean.isEmpty()) return null;
        ClipItem item = clipboardHistory.pushText(clean, origin, null);
        clearManualClipSyncHint();
        return item;
    }

    /** Manual door (tile or share sheet): push this text over the existing CB01 notify. */
    boolean pushClipToMac(String text, int origin) {
        if (!link.isMacConnected()) return false;
        String clean = text != null ? text.trim() : "";
        if (clean.isEmpty()) return false;
        ClipItem item = recordClipInHistory(clean, origin);
        if (item == null) {
            ClipItem latest = clipboardHistory.getLatest();
            if (latest != null && clean.equals(latest.textBody)) item = latest;
        }
        if (item == null) return false;
        if (bleClipboardServer == null || !bleClipboardServer.hasClipSubscribers()) return false;
        pendingOfflineClip = null;
        pendingOfflineClipItem = null;
        offlineClipGuardUntilMs = 0L;
        bleClipboardServer.notifyNewClip(item);
        return true;
    }

    /** Records an offline manual clip as history top so the Mac receives it on reconnect. */
    void queueOfflineClip(String text, int origin) {
        String clean = text != null ? text.trim() : "";
        if (clean.isEmpty()) return;
        if (link.isMacConnected()) {
            pushClipToMac(clean, origin);
            return;
        }
        ClipItem item = clipboardHistory.pushText(clean, origin, null);
        pendingOfflineClip = clean;
        pendingOfflineClipItem = item;
        pendingOfflineClipOrigin = origin;
        offlineClipGuardUntilMs = 0L;
        clearManualClipSyncHint();
        Log.i(AdbBleService.TAG, "Queued offline clip for Mac (" + clean.length() + " chars)");
    }

    /** Queues a manual (tile/share) clip while offline, starting the service if needed. */
    static void queueOfflineClip(Context context, String text, int origin) {
        String clean = text != null ? text.trim() : "";
        if (clean.isEmpty()) return;
        AdbBleService service = AdbBleService.getInstance();
        if (service != null) {
            service.clipboardController().queueOfflineClip(clean, origin);
            return;
        }
        sPendingOfflineClip = clean;
        sPendingOfflineClipOrigin = origin;
        Intent intent = new Intent(context, AdbBleService.class);
        context.startForegroundService(intent);
    }

    void clearHistoryAsync() {
        ClipboardHistory history = clipboardHistory;
        if (history == null) return;
        handoverExecutor.execute(history::clearAll);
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

    /** Pushes or queues a manual (tile/share) image, starting the service if needed. */
    static void pushManualImage(Context context, InputStream openedStream, Uri uri,
                                String mimeType, boolean isShare) {
        if (openedStream == null && uri == null) return;
        AdbBleService service = AdbBleService.getInstance();
        if (service != null) {
            service.clipboardController().processManualImage(openedStream, uri, mimeType, isShare);
            return;
        }
        queuePendingImageRequest(new PendingRawImage(openedStream, uri, mimeType, isShare));
        Intent intent = new Intent(context, AdbBleService.class);
        context.startForegroundService(intent);
    }

    /** Called by the reader once it holds the clip, or with null when it failed. */
    void completeFreshClip(long pullId, String text) {
        if (text != null) recordClipInHistory(text, ClipItem.ORIGIN_PHONE_COPY);
        if (pullId != activePullId) return;
        activePullId = 0L;
        Runnable answer = pendingPullAnswer;
        pendingPullAnswer = null;
        if (answer != null) {
            try {
                ServiceIo.runOnIo(ioExecutor, answer);
            } catch (Throwable ignored) {}
        }
    }

    void setClipText(String text) {
        ClipboardManager cm = (ClipboardManager) context.getSystemService(Context.CLIPBOARD_SERVICE);
        if (cm != null && text != null) {
            cm.setPrimaryClip(ClipData.newPlainText("text", text));
        }
    }

    void applyClipImage(Intent intent) {
        Log.i(AdbBleService.TAG, "SET_CLIP_IMAGE action received");
        String uriStr = intent.getStringExtra("uri");
        String pathStr = intent.getStringExtra("path");
        String mime = intent.getStringExtra("mime");
        if (mime == null) mime = "image/jpeg";
        if (uriStr != null && clipboardMonitor != null) {
            clipboardMonitor.setClipboardUri(Uri.parse(uriStr), mime);
        } else if (pathStr != null && clipboardMonitor != null) {
            clipboardMonitor.setClipboardFileOrUri(new File(pathStr), mime);
        }
    }

    void applyAutoSyncScreenshots(boolean enabled) {
        if (clipboardMonitor != null) {
            clipboardMonitor.setAutoSyncScreenshots(enabled);
            transfer.syncImageServerState();
        }
    }

    void clearPendingOnDestroy() {
        clearPendingImageRequest();
        synchronized (offlineImageLock) {
            if (pendingOfflineImage != null && pendingOfflineImage.file != null) {
                //noinspection ResultOfMethodCallIgnored
                FileOps.delete(pendingOfflineImage.file);
            }
            pendingOfflineImage = null;
        }
    }

    void stop() {
        if (clipboardMonitor != null) clipboardMonitor.stop();
        if (bleClipboardServer != null) bleClipboardServer.stop();
    }
}
