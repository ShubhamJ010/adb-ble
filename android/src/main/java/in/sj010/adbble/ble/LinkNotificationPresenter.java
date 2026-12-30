package in.sj010.adbble.ble;

import in.sj010.adbble.R;
import in.sj010.adbble.notify.HandoverNotifications;
import in.sj010.adbble.service.AdbBleService;
import in.sj010.adbble.transfer.ShareStore;

import android.app.Notification;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.bluetooth.BluetoothAdapter;
import android.content.Context;
import android.content.Intent;
import android.net.Uri;
import android.os.Handler;
import android.os.Looper;
import android.provider.Settings;

import java.util.concurrent.atomic.AtomicInteger;

/**
 * Builds and posts the ongoing link card, the tile state, and the received
 * share banner.
 */
public final class LinkNotificationPresenter {
    /** Narrow surface of the service that notification state needs. */
    public interface Host {
        Handler handler();

        NotificationManager notificationManager();

        boolean isMacConnected();

        boolean isMacAdbConnected();

        boolean isAdbWifiActive();

        int currentPort();

        String macDeviceName();

        String clipSyncHint();

        ShareStore shareStore();

        boolean incomingActive();

        long incomingReceived();

        long incomingTotal();

        HandoverNotifications handoverNotifications();

        void requestTileUpdate();
    }

    private final Context context;
    private final Host host;
    private final AtomicInteger receivedBurstCount = new AtomicInteger();
    private volatile String receivedBurstName;
    private volatile String lastTileStateKey;
    private final Runnable postReceived = this::flushReceivedNotification;

    public LinkNotificationPresenter(Context context, Host host) {
        this.context = context;
        this.host = host;
    }

    /** True when wireless ADB is active with a valid port and Mac is connected to it. */
    boolean isAdbConnected() {
        return host.isMacAdbConnected() && host.isAdbWifiActive() && host.currentPort() > 0;
    }

    /**
     * Ongoing link card: one line of status, no port, no wake action.
     * UI surfaces deliberately do not drive the BLE backend.
     */
    private static final class NotificationStatus {
        String title;
        String statusText;
        int priority = Notification.PRIORITY_MIN;
        boolean adbConnected;
        Integer shareProgress;
        Integer incomingProgress;
        String waitingShare;
    }

    public Notification buildSilentNotification() {
        Notification.Builder builder = new Notification.Builder(context, AdbBleService.CHANNEL_ID);
        BluetoothAdapter bt = BluetoothAdapter.getDefaultAdapter();
        boolean btEnabled = bt != null && bt.isEnabled();
        String macName = host.macDeviceName() != null ? host.macDeviceName() : "Mac";
        NotificationStatus status = baseNotificationStatus(macName, btEnabled);
        applyShareStatus(status, macName);
        applyIncomingStatus(status, macName);
        Intent infoIntent = new Intent(
                Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                Uri.parse("package:" + context.getPackageName()));
        infoIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        PendingIntent infoPi = PendingIntent.getActivity(
                context, 104, infoIntent,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        builder.setSmallIcon(status.adbConnected ? R.drawable.ic_adb : R.drawable.ic_ble_only)
                .setContentTitle(status.title)
                .setContentText(status.statusText)
                .setContentIntent(infoPi)
                .setOngoing(true)
                .setVisibility(Notification.VISIBILITY_SECRET)
                .setOnlyAlertOnce(true)
                .setPriority(status.priority);
        Integer progress = status.shareProgress != null ? status.shareProgress : status.incomingProgress;
        if (progress != null) builder.setProgress(100, progress, false);
        addSilentNotificationActions(builder, status.waitingShare != null, btEnabled);
        return builder.build();
    }

    private NotificationStatus baseNotificationStatus(String macName, boolean btEnabled) {
        NotificationStatus status = new NotificationStatus();
        status.title = macName;
        status.adbConnected = btEnabled && isAdbConnected();
        if (!btEnabled) {
            status.statusText = "Bluetooth off";
            status.priority = Notification.PRIORITY_LOW;
        } else if (status.adbConnected) {
            status.statusText = "Connected · ADB";
        } else if (host.isMacConnected()) {
            status.statusText = "Connected";
        } else {
            status.statusText = "Not connected";
        }
        String hint = host.clipSyncHint();
        if (host.isMacConnected() && hint != null) {
            status.statusText += " · " + hint;
            status.priority = Notification.PRIORITY_LOW;
        }
        return status;
    }

    private void applyShareStatus(NotificationStatus status, String macName) {
        ShareStore shareStore = host.shareStore();
        status.waitingShare = shareStore != null ? shareStore.batchName() : null;
        if (status.waitingShare == null) return;
        boolean folder = shareStore.isFolderBatch();
        int count = shareStore.count();
        boolean sending = shareStore.isTransferActive() && shareStore.totalBytes() > 0;
        if (sending) {
            int pct = Math.round(shareStore.fraction() * 100);
            status.shareProgress = pct;
            // SystemUI hides the text line behind a progress bar, so the
            // state has to live in the title to stay readable.
            status.title = (folder ? "Sending folder · " : "Sending · ") + pct + "%";
            status.statusText = macName;
        } else {
            status.statusText = folder
                    ? "Waiting for " + macName + " · " + count + " files"
                    : "Waiting for " + macName + ": " + status.waitingShare;
        }
        status.priority = Notification.PRIORITY_LOW;
    }

    private void applyIncomingStatus(NotificationStatus status, String macName) {
        long incomingTotal = host.incomingTotal();
        if (!host.incomingActive() || incomingTotal <= 0) return;
        int pct = (int) Math.max(0, Math.min(100,
                Math.round(host.incomingReceived() * 100.0 / incomingTotal)));
        status.incomingProgress = pct;
        status.title = "Receiving · " + pct + "%";
        status.statusText = macName;
        status.priority = Notification.PRIORITY_LOW;
    }

    private void addSilentNotificationActions(Notification.Builder builder,
                                              boolean hasWaitingShare, boolean btEnabled) {
        if (hasWaitingShare) {
            // One slot, one way out: cancelling frees the Android cache immediately.
            Intent cancelIntent = new Intent(context, AdbBleService.class);
            cancelIntent.setAction(AdbBleService.ACTION_CANCEL_SHARE);
            PendingIntent cancelPi = PendingIntent.getService(
                    context, 106, cancelIntent,
                    PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
            builder.addAction(new Notification.Action.Builder(null, "Cancel", cancelPi).build());
        }
        if (host.incomingActive()) {
            // Aborts the PUT on this side; the Mac's pill turns into Retry.
            Intent cancelIncoming = new Intent(context, AdbBleService.class);
            cancelIncoming.setAction(AdbBleService.ACTION_CANCEL_INCOMING);
            PendingIntent cancelPi = PendingIntent.getService(
                    context, 107, cancelIncoming,
                    PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
            builder.addAction(new Notification.Action.Builder(null, "Cancel", cancelPi).build());
        }
        // Only recovery action left: Bluetooth is off, so offer the system toggle.
        if (!btEnabled) {
            Intent btIntent = new Intent(Settings.ACTION_BLUETOOTH_SETTINGS);
            btIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            PendingIntent btPi = PendingIntent.getActivity(
                    context, 103, btIntent,
                    PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
            builder.addAction(new Notification.Action.Builder(null, "Bluetooth", btPi).build());
        }
    }

    /** Reposts the ongoing status notification on the main looper. */
    public void refreshSilentNotification() {
        NotificationManager notificationManager = host.notificationManager();
        if (notificationManager == null) return;
        if (Looper.myLooper() == Looper.getMainLooper()) {
            notificationManager.notify(AdbBleService.NOTIF_ID, buildSilentNotification());
        } else {
            host.handler().post(() -> {
                NotificationManager manager = host.notificationManager();
                if (manager != null) {
                    manager.notify(AdbBleService.NOTIF_ID, buildSilentNotification());
                }
            });
        }
    }

    public void requestTileUpdateIfChanged() {
        String name = host.macDeviceName() != null ? host.macDeviceName() : "";
        String key = host.isMacConnected() + "|" + isAdbConnected() + "|" + name;
        if (!key.equals(lastTileStateKey)) {
            lastTileStateKey = key;
            host.requestTileUpdate();
        }
    }

    /** One Mac share file landed: count it and wait for the quiet gap. */
    public void noteReceivedFile(String path) {
        if (receivedBurstCount.get() == 0) receivedBurstName = path;
        receivedBurstCount.incrementAndGet();
        host.handler().removeCallbacks(postReceived);
        // A folder send is one PUT per file; wait for the quiet gap.
        host.handler().postDelayed(postReceived, 1200);
    }

    /** The next file of the same batch starts: keep the count, hold the banner. */
    public void holdReceivedBanner() {
        host.handler().removeCallbacks(postReceived);
    }

    /** Abort the pending banner and clear the burst. */
    public void cancelReceivedBanner() {
        host.handler().removeCallbacks(postReceived);
        receivedBurstCount.set(0);
        receivedBurstName = null;
    }

    /** One banner per finished Mac -> phone share, after the last file lands. */
    private void flushReceivedNotification() {
        int count = receivedBurstCount.getAndSet(0);
        String path = receivedBurstName;
        receivedBurstName = null;
        HandoverNotifications handover = host.handoverNotifications();
        if (count == 0 || path == null || handover == null) return;
        handover.postReceived(count, path, host.macDeviceName());
    }
}
