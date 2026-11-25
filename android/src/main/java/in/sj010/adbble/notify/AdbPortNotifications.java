package in.sj010.adbble.notify;

import in.sj010.adbble.R;
import in.sj010.adbble.adb.AdbWifi;
import in.sj010.adbble.service.AdbPortService;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.os.Build;

import java.util.Objects;

/**
 * Single notification channel (`adb_port_channel`) for wireless ADB:
 * - Surfaces port updates (`ip:port`) when wireless ADB starts or changes port.
 * - On Mac refresh/request, surfaces "No Shizuku" or a tappable "Allow" prompt
 *   that launches Shizuku's permission flow headlessly.
 */
public final class AdbPortNotifications {
    public static final String CHANNEL_ID = "adb_port_channel";
    private static final int NOTIF_ID = 1002;
    private static final int PERM_REQUEST_CODE = 2001;

    private final Context context;
    private final NotificationManager manager;

    private String lastIp = null;
    private int lastPort = 0;
    private boolean showingPrompt = false;

    public AdbPortNotifications(Context context, NotificationManager manager) {
        this.context = context.getApplicationContext();
        this.manager = manager;
        createChannel();
    }

    private void createChannel() {
        if (manager == null || Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return;

        NotificationChannel channel = new NotificationChannel(
                CHANNEL_ID,
                "ADB Port",
                NotificationManager.IMPORTANCE_DEFAULT
        );
        channel.setDescription("Wireless ADB port updates and Shizuku permission prompts");
        channel.setShowBadge(false);
        channel.enableLights(false);
        channel.enableVibration(false);
        channel.setSound(null, null);
        manager.createNotificationChannel(channel);
    }

    public synchronized void onEndpointUpdated(String ip, int port, boolean forceNotify) {
        if (manager == null) return;
        if (port <= 0 || ip == null || ip.isEmpty() || "0.0.0.0".equals(ip)) {
            if (lastPort != 0) {
                lastPort = 0;
                lastIp = null;
                if (!showingPrompt) {
                    manager.cancel(NOTIF_ID);
                }
            }
            return;
        }
        if (!forceNotify && !showingPrompt && port == lastPort && Objects.equals(ip, lastIp)) {
            return;
        }
        lastIp = ip;
        lastPort = port;
        showingPrompt = false;

        if (!canPost()) return;
        Notification.Builder builder = baseBuilder("ADB · :" + port, ip + ":" + port);
        manager.notify(NOTIF_ID, builder.build());
    }

    public synchronized void onStatusPrompt(byte status) {
        if (manager == null) return;

        if (status == AdbWifi.STATUS_READY || status == AdbWifi.STATUS_ACTIVE) {
            clearPrompt();
            return;
        }

        if (!canPost()) return;

        final Notification.Builder builder;
        switch (status) {
            case AdbWifi.STATUS_NO_SHIZUKU_APP:
                builder = baseBuilder("No Shizuku", "Install Shizuku or Sui to enable ADB");
                break;
            case AdbWifi.STATUS_SHIZUKU_STOPPED:
                builder = baseBuilder("No Shizuku", "Start Shizuku on phone to enable ADB");
                break;
            case AdbWifi.STATUS_SHIZUKU_NO_PERM:
                PendingIntent permPi = permissionPendingIntent();
                builder = baseBuilder("Shizuku permission needed", "Tap Allow to grant ADB BLE access")
                        .setContentIntent(permPi)
                        .addAction(new Notification.Action.Builder(null, "Allow", permPi).build());
                break;
            case AdbWifi.STATUS_ERROR:
                builder = baseBuilder("ADB error", "Enable Wireless debugging in Developer options");
                break;
            default:
                return;
        }

        showingPrompt = true;
        manager.notify(NOTIF_ID, builder.build());
    }

    public synchronized void clearPrompt() {
        if (manager == null) return;
        showingPrompt = false;
        if (lastPort <= 0) {
            manager.cancel(NOTIF_ID);
        }
    }

    public synchronized void dismiss() {
        showingPrompt = false;
        if (manager != null) {
            manager.cancel(NOTIF_ID);
        }
    }

    private PendingIntent permissionPendingIntent() {
        Intent intent = new Intent(context, AdbPortService.class);
        intent.setAction(AdbPortService.ACTION_REQUEST_SHIZUKU_PERM);
        int flags = PendingIntent.FLAG_UPDATE_CURRENT
                | (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M ? PendingIntent.FLAG_IMMUTABLE : 0);
        return PendingIntent.getService(context, PERM_REQUEST_CODE, intent, flags);
    }

    private Notification.Builder baseBuilder(String title, String text) {
        Notification.Builder builder = Build.VERSION.SDK_INT >= Build.VERSION_CODES.O
                ? new Notification.Builder(context, CHANNEL_ID)
                : new Notification.Builder(context);
        return builder.setSmallIcon(R.drawable.ic_adb)
                .setContentTitle(title)
                .setContentText(text)
                .setOnlyAlertOnce(false)
                .setAutoCancel(true);
    }

    private boolean canPost() {
        return Build.VERSION.SDK_INT < 33
                || context.checkSelfPermission("android.permission.POST_NOTIFICATIONS") == PackageManager.PERMISSION_GRANTED;
    }
}
