package in.sj010.adbble.clipboard;

import in.sj010.adbble.FileOps;
import in.sj010.adbble.service.AdbBleService;
import in.sj010.adbble.transfer.ClipImageServer;

import android.content.Context;
import android.content.Intent;
import android.net.Uri;
import android.os.SystemClock;
import android.util.Log;

import java.io.File;
import java.io.InputStream;

/** Owns image clipboard staging, offline image queue and Mac image delivery. */
public final class ClipboardImageTransfer {
    private final ClipboardController c;

    private static final Object PENDING_IMAGE_LOCK = new Object();
    private static PendingRawImage pendingImageRequest = null;

    private final Object offlineImageLock = new Object();
    private PendingImage pendingOfflineImage = null;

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

    ClipboardImageTransfer(ClipboardController c) {
        this.c = c;
    }

    static void closeQuietly(InputStream is) {
        if (is == null) return;
        try {
            is.close();
        } catch (Throwable ignored) {
        }
    }

    static PendingRawImage takePendingImageRequest() {
        synchronized (PENDING_IMAGE_LOCK) {
            PendingRawImage req = pendingImageRequest;
            pendingImageRequest = null;
            return req;
        }
    }

    static void queuePendingImageRequest(PendingRawImage request) {
        synchronized (PENDING_IMAGE_LOCK) {
            if (pendingImageRequest != null) {
                closeQuietly(pendingImageRequest.openedStream);
            }
            pendingImageRequest = request;
        }
    }

    static void clearPendingImageRequest() {
        synchronized (PENDING_IMAGE_LOCK) {
            if (pendingImageRequest != null) {
                closeQuietly(pendingImageRequest.openedStream);
                pendingImageRequest = null;
            }
        }
    }

    void processManualImage(InputStream openedStream, Uri uri, String mimeType, boolean isShare) {
        try {
            c.ioExecutor.execute(() -> {
                if (c.clipboardMonitor == null) {
                    closeQuietly(openedStream);
                    return;
                }
                String effectiveMime = (mimeType != null && mimeType.startsWith("image/")) ? mimeType : "image/png";
                ClipboardMonitor.StagedImage staged = c.clipboardMonitor.stageImageInput(openedStream, uri, effectiveMime);
                if (staged == null) {
                    c.host.showToast("Could not read image");
                    return;
                }
                if (!isShare && ClipboardEchoGuard.get().consumeShaEcho(staged.sha256)) {
                    //noinspection ResultOfMethodCallIgnored
                    FileOps.delete(staged.file);
                    return;
                }
                if (!isShare && c.host.isMacConnected() && !c.clipboardMonitor.isSyncClipboardImagesEnabled()) {
                    //noinspection ResultOfMethodCallIgnored
                    FileOps.delete(staged.file);
                    c.host.showToast("Enable image sync on Mac");
                    return;
                }
                int origin = isShare ? ClipItem.ORIGIN_SHARE : ClipItem.ORIGIN_TILE;
                ClipItem item = c.history().recordImage(
                        staged.file, effectiveMime, staged.sha256, origin, null, null);
                if (item == null) return;
                File canonical = ClipImageServer.contentAddressedFile(c.context, staged.sha256, effectiveMime);
                if (c.host.isMacConnected()) {
                    sendImageToMac(canonical, canonical.length(), staged.sha256, item);
                    if (isShare) {
                        c.host.showToast("Sent to Mac");
                    }
                    return;
                }
                synchronized (offlineImageLock) {
                    pendingOfflineImage = new PendingImage(
                            canonical, canonical.length(), effectiveMime, staged.sha256, item);
                }
                c.host.showToast("Saved for Mac");
                Log.i(AdbBleService.TAG, "Queued offline image for Mac (" + staged.sizeBytes + " bytes)");
            });
        } catch (Throwable t) {
            closeQuietly(openedStream);
        }
    }

    void sendImageToMac(File imageFile, long sizeBytes, String sha256, ClipItem item) {
        in.sj010.adbble.ble.BleClipboardServer ble = c.ble();
        ClipImageServer imageServer = c.host.clipImageServer();
        if (!c.host.isMacConnected() || imageServer == null || ble == null) return;
        if (imageFile == null || !imageFile.exists() || item == null) return;
        int port = imageServer.isRunning() ? imageServer.getPort() : imageServer.start();
        int psm = c.host.assetPsmOrStart();
        byte[] shaBytes = ClipImageServer.hexToBytes(sha256);
        ble.notifyImageAvailable(
                port, (int) sizeBytes, shaBytes, psm, item.seq, item.lastCopiedAtMs);
    }

    void flushPendingOfflineImage() {
        PendingImage pending;
        synchronized (offlineImageLock) {
            pending = pendingOfflineImage;
            if (pending == null || !c.host.isMacConnected() || c.ble() == null) return;
            if (!c.ble().hasImageSubscribers()) return;
            if (c.clipboardMonitor != null && !c.clipboardMonitor.isSyncClipboardImagesEnabled()) return;
            pendingOfflineImage = null;
        }
        if (pending.file == null || !pending.file.exists() || pending.item == null) return;
        sendImageToMac(pending.file, pending.sizeBytes, pending.sha256, pending.item);
        Log.i(AdbBleService.TAG, "Delivered queued offline image on Mac subscribe (" + pending.sizeBytes + " bytes)");
    }

    void flushPendingOfflineClip() {
        String pending = c.pendingOfflineClip;
        if (pending == null || !c.host.isMacConnected() || c.ble() == null) return;
        if (!c.ble().hasClipSubscribers()) return;
        c.pendingOfflineClip = null;
        ClipItem item = c.pendingOfflineClipItem;
        c.pendingOfflineClipItem = null;
        // Briefly guard reconnect CB01 pulls so Tier 2 does not replace a
        // Share/Tile clip with whatever happens to sit on the system clipboard.
        c.offlineClipGuardUntilMs = SystemClock.elapsedRealtime() + 2_500L;
        if (item == null) item = c.history().pushText(pending, c.pendingOfflineClipOrigin, null);
        if (item != null) c.ble().notifyNewClip(item);
        Log.i(AdbBleService.TAG, "Delivered queued offline clip on Mac subscribe (" + pending.length() + " chars)");
    }

    public void clearPendingOnDestroy() {
        clearPendingImageRequest();
        synchronized (offlineImageLock) {
            if (pendingOfflineImage != null && pendingOfflineImage.file != null) {
                //noinspection ResultOfMethodCallIgnored
                FileOps.delete(pendingOfflineImage.file);
            }
            pendingOfflineImage = null;
        }
    }

    /** Pushes or queues a manual (tile/share) image, starting the service if needed. */
    public static void pushManualImage(Context context, InputStream openedStream, Uri uri,
                                String mimeType, boolean isShare) {
        if (openedStream == null && uri == null) return;
        AdbBleService service = AdbBleService.getInstance();
        if (service != null) {
            service.clipboardController().images.processManualImage(openedStream, uri, mimeType, isShare);
            return;
        }
        queuePendingImageRequest(new PendingRawImage(openedStream, uri, mimeType, isShare));
        Intent intent = new Intent(context, AdbBleService.class);
        context.startForegroundService(intent);
    }
}
