package in.sj010.adbble.service;

import in.sj010.adbble.ble.BleClipboardServer;
import in.sj010.adbble.transfer.AssetStore;
import in.sj010.adbble.transfer.ShareStore;
import in.sj010.adbble.transfer.TransferRoutes;

import android.content.Context;
import android.content.Intent;
import android.os.Handler;
import android.util.Log;

import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.ExecutorService;

/** Owns shares, storage wake and server wiring for transfers. */
final class TransferController {
    private final Context context;
    private final Handler handler;
    private final ExecutorService ioExecutor;
    private final LinkNotificationPresenter notifications;

    private LinkController link;
    private ClipboardController clipboard;
    private SystemController system;

    final TransferRoutes transferRoutes = new TransferRoutes();
    final TransferUploads uploads;
    TransferServers servers;
    AssetStore assetStore;
    ShareStore shareStore;
    /** Share Sheet inputs queued before the service process existed. */
    private static final Object sPendingShareLock = new Object();
    static List<ShareStore.Input> sPendingShareInputs = null;

    TransferController(Context context, Handler handler, ExecutorService ioExecutor,
                       LinkNotificationPresenter notifications) {
        this.context = context;
        this.handler = handler;
        this.ioExecutor = ioExecutor;
        this.notifications = notifications;
        this.uploads = new TransferUploads(notifications);
    }

    void bind(LinkController link, ClipboardController clipboard, EndpointController endpoint,
              SystemController system) {
        this.link = link;
        this.clipboard = clipboard;
        this.system = system;
        this.servers = new TransferServers(context, ioExecutor, transferRoutes,
                link, clipboard, endpoint, system);
    }

    static List<ShareStore.Input> takePendingShareInputs() {
        synchronized (sPendingShareLock) {
            List<ShareStore.Input> queued = sPendingShareInputs;
            sPendingShareInputs = null;
            return queued;
        }
    }

    static void queuePendingShareInputs(List<ShareStore.Input> inputs) {
        synchronized (sPendingShareLock) {
            sPendingShareInputs = new ArrayList<>(inputs);
        }
    }

    static void clearPendingShareInputs() {
        synchronized (sPendingShareLock) {
            sPendingShareInputs = null;
        }
    }

    ShareStore shareStore() { return shareStore; }
    AssetStore assetStore() { return assetStore; }
    TransferRoutes routes() { return transferRoutes; }

    void initShareStore() {
        assetStore = new AssetStore(context);
        shareStore = new ShareStore(context);
        shareStore.setListener(this::onShareChanged);
        shareStore.setProgressListener(this::onShareProgress);
        List<ShareStore.Input> bootShare = takePendingShareInputs();
        if (bootShare != null) stageShare(bootShare);
    }

    void initTransferServers() {
        servers.init(assetStore, shareStore);
    }

    void installFsTransferListener() {
        servers.installFsTransferListener(uploads);
    }

    /** Tells the Mac how many shares wait; 0 clears its ghost rows. */
    void notifyShareManifest() {
        BleClipboardServer ble = clipboard.ble();
        if (ble == null) return;
        ble.notifyShareAvailable(shareStore != null ? shareStore.count() : 0);
    }

    /** Stages off the BLE thread: a large share copy must never block a callback. */
    void stageShare(List<ShareStore.Input> inputs) {
        try {
            ioExecutor.execute(() -> {
                if (shareStore == null) return;
                shareStore.replace(inputs, link.isMacConnected());
                if (link.isMacConnected()) system.showToast("Waiting for Mac");
                Log.i(AdbBleService.TAG, "share batch ready (" + shareStore.count() + " file(s))");
            });
        } catch (Throwable t) {
            // Service is tearing down: drop the opened streams instead of leaking them.
            for (ShareStore.Input input : inputs) {
                if (input.stream != null) {
                    try {
                        input.stream.close();
                    } catch (Throwable ignored) {
                    }
                }
            }
            Log.w(AdbBleService.TAG, "share stage rejected: " + t.getMessage());
        }
    }

    void stagePendingShare() {
        List<ShareStore.Input> queued = takePendingShareInputs();
        if (queued != null) stageShare(queued);
    }

    void cancelShare() {
        if (shareStore != null) shareStore.cancel();
    }

    /** Main-thread refresh after the slot changed (staged, downloaded or cancelled). */
    private void onShareChanged() {
        handler.post(() -> {
            notifications.refreshSilentNotification();
            notifyShareManifest();
        });
    }

    /** Throttled by {@link ShareStore}; just repaints the ongoing card. */
    private void onShareProgress() {
        handler.post(() -> notifications.refreshSilentNotification());
    }

    void clearPending() {
        if (shareStore != null) shareStore.clear();
        clearPendingShareInputs();
    }

    /**
     * Hands a Share Sheet batch to the service. Streams are already open, so
     * the activity can finish without losing its temporary URI grant.
     */
    static void pushManualShare(Context context, List<ShareStore.Input> inputs) {
        if (inputs == null || inputs.isEmpty()) return;
        AdbBleService service = AdbBleService.getInstance();
        if (service != null) {
            service.transferController().stageShare(inputs);
            return;
        }
        queuePendingShareInputs(inputs);
        Intent intent = new Intent(context, AdbBleService.class);
        intent.setAction(AdbBleService.ACTION_STAGE_SHARE);
        context.startForegroundService(intent);
    }
}
