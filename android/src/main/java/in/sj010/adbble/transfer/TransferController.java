package in.sj010.adbble.transfer;

import in.sj010.adbble.ble.BleClipboardServer;
import in.sj010.adbble.ble.LinkNotificationPresenter;
import in.sj010.adbble.clipboard.ClipboardMonitor;
import in.sj010.adbble.service.AdbBleService;

import android.app.NotificationManager;
import android.content.Context;
import android.content.Intent;
import android.os.Handler;
import android.util.Log;

import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.ExecutorService;

/** Owns shares, storage wake and server wiring for transfers. */
public final class TransferController {
    /** Narrow dependency surface required by transfer orchestration. */
    public interface Host {
        boolean isMacConnected();

        BleClipboardServer ble();

        ClipboardMonitor monitor();

        void registerClipboardRoutes(TransferRoutes routes);

        NotificationManager notificationManager();

        void broadcastNotifConfigIfSubscribed();

        void showToast(String message);
    }

    private final Context context;
    private final Handler handler;
    private final ExecutorService ioExecutor;
    private final LinkNotificationPresenter notifications;
    private final Host host;

    final TransferRoutes transferRoutes = new TransferRoutes();
    public final TransferUploads uploads;
    public final TransferServers servers;
    AssetStore assetStore;
    ShareStore shareStore;
    /** Share Sheet inputs queued before the service process existed. */
    private static final Object sPendingShareLock = new Object();
    static List<ShareStore.Input> sPendingShareInputs = null;

    public TransferController(Context context, Handler handler, ExecutorService ioExecutor,
                              LinkNotificationPresenter notifications, Host host) {
        this.context = context;
        this.handler = handler;
        this.ioExecutor = ioExecutor;
        this.notifications = notifications;
        this.host = host;
        this.uploads = new TransferUploads(notifications);
        this.servers = new TransferServers(context, ioExecutor, transferRoutes, host);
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

    public ShareStore shareStore() { return shareStore; }
    public AssetStore assetStore() { return assetStore; }
    TransferRoutes routes() { return transferRoutes; }

    public void initShareStore() {
        assetStore = new AssetStore(context);
        shareStore = new ShareStore(context);
        shareStore.setListener(this::onShareChanged);
        shareStore.setProgressListener(this::onShareProgress);
        List<ShareStore.Input> bootShare = takePendingShareInputs();
        if (bootShare != null) stageShare(bootShare);
    }

    public void initTransferServers() {
        servers.init(assetStore, shareStore);
    }

    public void installFsTransferListener() {
        servers.installFsTransferListener(uploads);
    }

    /** Tells the Mac how many shares wait; 0 clears its ghost rows. */
    public void notifyShareManifest() {
        BleClipboardServer ble = host.ble();
        if (ble == null) return;
        ble.notifyShareAvailable(shareStore != null ? shareStore.count() : 0);
    }

    /** Stages off the BLE thread: a large share copy must never block a callback. */
    public void stageShare(List<ShareStore.Input> inputs) {
        try {
            ioExecutor.execute(() -> {
                if (shareStore == null) return;
                shareStore.replace(inputs, host.isMacConnected());
                if (host.isMacConnected()) host.showToast("Waiting for Mac");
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

    public void stagePendingShare() {
        List<ShareStore.Input> queued = takePendingShareInputs();
        if (queued != null) stageShare(queued);
    }

    public void cancelShare() {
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

    public void clearPending() {
        if (shareStore != null) shareStore.clear();
        clearPendingShareInputs();
    }

    /**
     * Hands a Share Sheet batch to the service. Streams are already open, so
     * the activity can finish without losing its temporary URI grant.
     */
    public static void pushManualShare(Context context, List<ShareStore.Input> inputs) {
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
