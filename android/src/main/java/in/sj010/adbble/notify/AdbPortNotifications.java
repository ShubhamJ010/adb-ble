package in.sj010.adbble.notify;

import in.sj010.adbble.R;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.content.Context;
import android.content.pm.PackageManager;
import android.os.Build;

import java.util.Objects;

/**
 * Dedicated notification channel that surfaces whenever the Enhanced ADB
 * wireless port is assigned or updated, and clears when ADB Wi-Fi stops.
 */
public final class AdbPortNotifications {
    public static final String CHANNEL_ID = "enhanced_adb_port_channel";
    private static final int NOTIF_ID = 1002;

    private final Context context;
    private final NotificationManager manager;

    private String lastIp = null;
    private int lastPort = 0;

    public AdbPortNotifications(Context context, NotificationManager manager) {
        this.context = context.getApplicationContext();
        this.manager = manager;
        createChannel();
    }

    private void createChannel() {
        if (manager == null || Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return;
        NotificationChannel channel = new NotificationChannel(
                CHANNEL_ID,
                "Enhanced ADB Port",
                NotificationManager.IMPORTANCE_DEFAULT
        );
        channel.setDescription("Notifies when the wireless ADB port updates");
        channel.setShowBadge(false);
        channel.enableLights(false);
        channel.enableVibration(false);
        channel.setSound(null, null);
        manager.createNotificationChannel(channel);
    }

    public synchronized void onEndpointUpdated(String ip, int port) {
        if (manager == null) return;
        if (port <= 0 || ip == null || ip.isEmpty() || "0.0.0.0".equals(ip)) {
            if (lastPort != 0) {
                lastPort = 0;
                lastIp = null;
                manager.cancel(NOTIF_ID);
            }
            return;
        }
        if (port == lastPort && Objects.equals(ip, lastIp)) {
            return;
        }
        lastIp = ip;
        lastPort = port;

        if (!canPost()) return;

        Notification.Builder builder = Build.VERSION.SDK_INT >= Build.VERSION_CODES.O
                ? new Notification.Builder(context, CHANNEL_ID)
                : new Notification.Builder(context);

        builder.setSmallIcon(R.drawable.ic_adb)
                .setContentTitle("Enhanced ADB · :" + port)
                .setContentText(ip + ":" + port)
                .setOnlyAlertOnce(false)
                .setAutoCancel(true);

        manager.notify(NOTIF_ID, builder.build());
    }

    private boolean canPost() {
        return Build.VERSION.SDK_INT < 33
                || context.checkSelfPermission("android.permission.POST_NOTIFICATIONS") == PackageManager.PERMISSION_GRANTED;
    }
}
