package in.sj010.adbble.service;

import in.sj010.adbble.FileOps;
import in.sj010.adbble.clipboard.ClipItem;
import in.sj010.adbble.clipboard.ClipboardEchoGuard;
import in.sj010.adbble.clipboard.ClipboardMonitor;
import in.sj010.adbble.transfer.ClipImageServer;

import android.content.Context;
import android.content.Intent;
import android.net.Uri;
import android.os.SystemClock;
import android.util.Log;

import java.io.File;
import java.io.InputStream;

/** Owns image clipboard staging, offline image queue and Mac image delivery. */
final class ClipboardImageTransfer {
    private final ClipboardController c;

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
        synchronized (ClipboardController.sPendingImageLock) {
            PendingRawImage req = ClipboardController.sPendingImageRequest;
            ClipboardController.sPendingImageRequest = null;
            return req;
        }
    }

    static void queuePendingImageRequest(PendingRawImage request) {
        synchronized (ClipboardController.sPendingImageLock) {
            if (ClipboardController.sPendingImageRequest != null) {
                closeQuietly(ClipboardController.sPendingImageRequest.openedStream);
            }
            ClipboardController.sPendingImageRequest = request;
        }
    }

    static void clearPendingImageRequest() {
        synchronized (ClipboardController.sPendingImageLock) {
            if (ClipboardController.sPendingImageRequest != null) {
                closeQuietly(ClipboardController.sPendingImageRequest.openedStream);
                ClipboardController.sPendingImageRequest = null;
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
                    c.system.showToast("Could not read image");
                    return;
                }
                if (!isShare && ClipboardEchoGuard.get().consumeShaEcho(staged.sha256)) {
                    //noinspection ResultOfMethodCallIgnored
                    FileOps.delete(staged.file);
                    return;
                }
                if (!isShare && c.link.isMacConnected() && !c.clipboardMonitor.isSyncClipboardImagesEnabled()) {
                    //noinspection ResultOfMethodCallIgnored
                    FileOps.delete(staged.file);
                    c.system.showToast("Enable image sync on Mac");
                    return;
                }
                int origin = isShare ? ClipItem.ORIGIN_SHARE : ClipItem.ORIGIN_TILE;
                ClipItem item = c.history().recordImage(
                        staged.file, effectiveMime, staged.sha256, origin, null, null);
                if (item == null) return;
                File canonical = ClipImageServer.contentAddressedFile(c.context, staged.sha256, effectiveMime);
                if (c.link.isMacConnected()) {
                    sendImageToMac(canonical, canonical.length(), staged.sha256, item);
                    if (isShare) {
                        c.system.showToast("Sent to Mac");
                    }
                    return;
                }
                synchronized (c.offlineImageLock) {
                    c.pendingOfflineImage = new PendingImage(
                            canonical, canonical.length(), effectiveMime, staged.sha256, item);
                }
                c.system.showToast("Saved for Mac");
                Log.i(AdbBleService.TAG, "Queued offline image for Mac (" + staged.sizeBytes + " bytes)");
            });
        } catch (Throwable t) {
            closeQuietly(openedStream);
        }
    }

    void sendImageToMac(File imageFile, long sizeBytes, String sha256, ClipItem item) {
        in.sj010.adbble.ble.BleClipboardServer ble = c.ble();
        ClipImageServer imageServer = c.transfer.servers.clipImageServer();
        if (!c.link.isMacConnected() || imageServer == null || ble == null) return;
        if (imageFile == null || !imageFile.exists() || item == null) return;
        int port = imageServer.isRunning() ? imageServer.getPort() : imageServer.start();
        int psm = c.transfer.servers.assetPsmOrStart();
        byte[] shaBytes = ClipImageServer.hexToBytes(sha256);
        ble.notifyImageAvailable(
                port, (int) sizeBytes, shaBytes, psm, item.seq, item.lastCopiedAtMs);
    }

    void flushPendingOfflineImage() {
        PendingImage pending;
        synchronized (c.offlineImageLock) {
            pending = c.pendingOfflineImage;
            if (pending == null || !c.link.isMacConnected() || c.ble() == null) return;
            if (!c.ble().hasImageSubscribers()) return;
            if (c.clipboardMonitor != null && !c.clipboardMonitor.isSyncClipboardImagesEnabled()) return;
            c.pendingOfflineImage = null;
        }
        if (pending.file == null || !pending.file.exists() || pending.item == null) return;
        sendImageToMac(pending.file, pending.sizeBytes, pending.sha256, pending.item);
        Log.i(AdbBleService.TAG, "Delivered queued offline image on Mac subscribe (" + pending.sizeBytes + " bytes)");
    }

    void flushPendingOfflineClip() {
        String pending = c.pendingOfflineClip;
        if (pending == null || !c.link.isMacConnected() || c.ble() == null) return;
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

    void clearPendingOnDestroy() {
        clearPendingImageRequest();
        synchronized (c.offlineImageLock) {
            if (c.pendingOfflineImage != null && c.pendingOfflineImage.file != null) {
                //noinspection ResultOfMethodCallIgnored
                FileOps.delete(c.pendingOfflineImage.file);
            }
            c.pendingOfflineImage = null;
        }
    }

    /** Pushes or queues a manual (tile/share) image, starting the service if needed. */
    static void pushManualImage(Context context, InputStream openedStream, Uri uri,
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
