package in.sj010.adbble.service;

import in.sj010.adbble.R;
import in.sj010.adbble.ble.BleClipboardServer;
import in.sj010.adbble.transfer.AssetStore;
import in.sj010.adbble.transfer.ClipImageServer;
import in.sj010.adbble.transfer.FsServer;
import in.sj010.adbble.transfer.L2capAssetServer;
import in.sj010.adbble.transfer.ShareStore;
import in.sj010.adbble.transfer.TransferRoutes;

import android.app.Notification;
import android.app.PendingIntent;
import android.bluetooth.BluetoothDevice;
import android.content.Context;
import android.content.Intent;
import android.net.Uri;
import android.os.Build;
import android.os.Environment;
import android.os.Handler;
import android.provider.Settings;
import android.util.Log;

import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.ExecutorService;

/** Owns transfer servers (HTTP/L2CAP/Fs), shares, storage wake and incoming PUT state. */
final class TransferController {
    private final Context context;
    private final Handler handler;
    private final ExecutorService ioExecutor;
    private final LinkNotificationPresenter notifications;

    private LinkController link;
    private ClipboardController clipboard;
    private EndpointController endpoint;
    private SystemController system;

    final TransferRoutes transferRoutes = new TransferRoutes();
    AssetStore assetStore;
    ClipImageServer clipImageServer;
    FsServer fsServer;
    L2capAssetServer l2capAssetServer;
    ShareStore shareStore;
    /** Mac -> phone PUT progress mirrored onto the ongoing card (no queue, no thread). */
    volatile boolean incomingActive;
    volatile long incomingReceived;
    volatile long incomingTotal;
    volatile boolean incomingAppShare;
    /** Share Sheet inputs queued before the service process existed. */
    private static final Object sPendingShareLock = new Object();
    static List<ShareStore.Input> sPendingShareInputs = null;

    TransferController(Context context, Handler handler, ExecutorService ioExecutor,
                       LinkNotificationPresenter notifications) {
        this.context = context;
        this.handler = handler;
        this.ioExecutor = ioExecutor;
        this.notifications = notifications;
    }

    void bind(LinkController link, ClipboardController clipboard, EndpointController endpoint,
              SystemController system) {
        this.link = link;
        this.clipboard = clipboard;
        this.endpoint = endpoint;
        this.system = system;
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

    boolean isIncomingActive() { return incomingActive; }
    long incomingReceived() { return incomingReceived; }
    long incomingTotal() { return incomingTotal; }
    FsServer fsServer() { return fsServer; }
    L2capAssetServer l2capServer() { return l2capAssetServer; }
    ShareStore shareStore() { return shareStore; }
    ClipImageServer clipImageServer() { return clipImageServer; }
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
        assetStore.registerRoutes(transferRoutes);
        clipboard.registerClipboardRoutes(transferRoutes);
        BleClipboardServer ble = clipboard.ble();
        clipImageServer = new ClipImageServer(context, transferRoutes);
        fsServer = new FsServer(context, transferRoutes, shareStore);
        fsServer.setListener(() -> {
            // Idle sleep closed the port: tell the Mac it must wake us again.
            if (clipboard.ble() != null) {
                clipboard.ble().notifyFsResult(0, "0.0.0.0");
            }
        });
        l2capAssetServer = new L2capAssetServer(context, transferRoutes);
        if (ble != null) {
            ble.setL2capReadySupplier(() -> l2capAssetServer != null && l2capAssetServer.getPsm() > 0);
        }
    }

    void installFsTransferListener() {
        if (fsServer == null) return;
        fsServer.setTransferListener(new FsServer.TransferListener() {
            // Mac -> phone PUT bytes. The phone mirrors progress, may abort the
            // body, and reports the finished share; the Mac still owns Retry.
            @Override
            public void onUploadStart(String label, long total, boolean appShare) {
                handleUploadStart(total, appShare);
            }

            @Override
            public void onUploadProgress(long received, long total) {
                handleUploadProgress(received, total);
            }

            @Override
            public void onUploadEnd(boolean stored, String path) {
                handleUploadEnd(stored, path);
            }
        });
    }

    private void handleUploadProgress(long received, long total) {
        incomingReceived = received;
        incomingTotal = total;
        notifications.refreshSilentNotification();
    }

    private void handleUploadEnd(boolean stored, String path) {
        incomingActive = false;
        incomingReceived = 0;
        incomingTotal = 0;
        boolean share = incomingAppShare;
        incomingAppShare = false;
        if (share && stored && path != null) {
            notifications.noteReceivedFile(path);
        }
        notifications.refreshSilentNotification();
    }

    private void handleUploadStart(long total, boolean appShare) {
        // The next file of the same batch: keep the count, hold the banner.
        notifications.holdReceivedBanner();
        incomingTotal = total;
        incomingReceived = 0;
        incomingAppShare = appShare;
        // A tiny file lands before the card could even be read.
        incomingActive = total >= AdbBleService.INCOMING_CARD_MIN_BYTES;
        notifications.refreshSilentNotification();
    }

    void cancelIncomingTransfer() {
        notifications.cancelReceivedBanner();
        if (fsServer != null) fsServer.cancelIncoming();
        notifications.refreshSilentNotification();
    }

    /**
     * Opens or closes the storage file server off the BLE thread. Started only
     * on a Mac mount request, so an unmounted Android has no extra port or thread.
     */
    void handleStorageCommand(byte opcode) {
        ioExecutor.execute(() -> {
            if (opcode == AdbBleService.FS_OP_STOP) {
                if (fsServer != null) fsServer.stop();
                if (clipboard.ble() != null) clipboard.ble().notifyFsResult(0, "0.0.0.0");
                return;
            }
            if (!Environment.isExternalStorageManager()) {
                Log.w(AdbBleService.TAG, "storage mount requested without All files access");
                promptFilesAccess();
                if (clipboard.ble() != null) clipboard.ble().notifyFsResult(0, "0.0.0.0");
                return;
            }
            if (fsServer == null) return;
            int port = fsServer.start();
            Log.i(AdbBleService.TAG, "storage mount request: port=" + port + " ip=" + fsServer.getIp());
            if (clipboard.ble() != null) clipboard.ble().notifyFsResult(port, fsServer.getIp());
        });
    }

    /** One tap to the system's All files access screen. No polling, no receiver. */
    private void promptFilesAccess() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return;
        Intent intent = new Intent(Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                Uri.parse("package:" + context.getPackageName()));
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        PendingIntent pi = PendingIntent.getActivity(context, 105, intent,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        Notification notif = new Notification.Builder(context, AdbBleService.CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_ble_only)
                .setContentTitle("Android storage")
                .setContentText("Allow all files access so your Mac can mount storage")
                .setContentIntent(pi)
                .setAutoCancel(true)
                .setPriority(Notification.PRIORITY_LOW)
                .build();
        if (system.notificationManager() != null) {
            system.notificationManager().notify(AdbBleService.FS_NOTIF_ID, notif);
        }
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

    void syncImageServerState() {
        if (clipImageServer == null || clipboard.monitor() == null) return;
        // Both transports share one lifetime (the GATT link). Otherwise the Mac
        // sees a PSM but no HTTP port and stays on the slow BLE path with Wi-Fi up.
        int portBefore = imagePortIfRunning();
        if (link.isMacConnected()) {
            imagePortOrStart();
        } else if (clipImageServer.isRunning()) {
            clipImageServer.stop();
        }
        boolean l2capChanged = syncL2capServerState();
        // The listener binds an ephemeral port/PSM; tell the Mac when either changes.
        if (imagePortIfRunning() != portBefore || l2capChanged) {
            endpoint.broadcastNotifConfigIfSubscribed();
        }
    }

    boolean syncL2capServerState() {
        if (l2capAssetServer == null) return false;
        boolean needL2cap = link.isMacConnected();
        int psmBefore = l2capAssetServer.getPsm();
        if (needL2cap && psmBefore == 0) {
            l2capAssetServer.start();
        } else if (!needL2cap && psmBefore != 0) {
            l2capAssetServer.stop();
        }
        return l2capAssetServer.getPsm() != psmBefore;
    }

    /** Image HTTP port, starting the server when needed. 0 when it cannot run. */
    int imagePortOrStart() {
        if (clipImageServer == null) return 0;
        return clipImageServer.isRunning() ? clipImageServer.getPort() : clipImageServer.start();
    }

    /** Current image HTTP port without starting anything. 0 when stopped. */
    int imagePortIfRunning() {
        return clipImageServer != null && clipImageServer.isRunning() ? clipImageServer.getPort() : 0;
    }

    int ensureHttpPort() {
        int httpPort = imagePortIfRunning();
        if (httpPort != 0 && clipImageServer != null && !clipImageServer.isBoundToCurrentWifi()) {
            // The Android changed Wi-Fi address: rebind so the Mac's new endpoint works.
            clipImageServer.stop();
            httpPort = clipImageServer.start();
        }
        if (httpPort == 0 && clipImageServer != null && link.isMacConnected()) {
            httpPort = clipImageServer.start();
        }
        return httpPort;
    }

    /** L2CAP asset PSM, starting the server when needed. 0 when it cannot run. */
    int assetPsmOrStart() {
        if (l2capAssetServer == null) return 0;
        int psm = l2capAssetServer.getPsm();
        return psm > 0 ? psm : l2capAssetServer.start();
    }

    int l2capPsm() {
        return l2capAssetServer != null ? l2capAssetServer.getPsm() : 0;
    }

    void sendImageServerReady(BluetoothDevice device) {
        BleClipboardServer ble = clipboard.ble();
        if (ble == null || clipImageServer == null) return;
        ble.notifyImageServerReady(device, imagePortOrStart(), assetPsmOrStart());
    }

    void stopServers() {
        if (clipImageServer != null) clipImageServer.stop();
        if (l2capAssetServer != null) l2capAssetServer.stop();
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
