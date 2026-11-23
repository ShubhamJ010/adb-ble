package in.sj010.adbble;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.Service;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.database.ContentObserver;
import android.net.Uri;
import android.os.Binder;
import android.os.Build;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.provider.Settings;
import android.util.Log;

import java.io.BufferedReader;
import java.io.FileInputStream;
import java.io.InputStreamReader;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.NetworkInterface;
import java.util.Enumeration;

import moe.shizuku.server.IRemoteProcess;
import moe.shizuku.server.IShizukuService;
import rikka.shizuku.Shizuku;

/**
 * Background foreground service managing ADB wireless port detection,
 * BLE beacon bursts, and bidirectional BLE clipboard synchronization.
 *
 * Runs silently with MIN priority notification (hidden from shade on modern Android).
 * Observes Global Settings (`adb_wifi_enabled`) and queries open TCP sockets via Shizuku
 * to extract the active ADB pairing/connection port.
 */
public class AdbPortService extends Service {
    private static final String TAG = "AdbPortService";
    private static final String CHANNEL_ID = "adb_silent_channel";
    private static final int NOTIF_ID = 1001;

    private static AdbPortService sInstance;

    private NotificationManager notificationManager;
    private final Handler handler = new Handler(Looper.getMainLooper());
    private ContentObserver settingsObserver;
    private BleAdbServer bleServer;

    private final ClipboardHistory clipboardHistory = new ClipboardHistory();
    private ClipboardMonitor clipboardMonitor;
    private BleClipboardServer bleClipboardServer;

    private volatile int currentPort = 0;
    private volatile String currentIp = "0.0.0.0";
    private volatile boolean isAdbWifiActive = false;
    private final java.util.concurrent.atomic.AtomicBoolean isHandlingProbe = new java.util.concurrent.atomic.AtomicBoolean(false);

    /** Listener notified when the resolved IP or port changes. */
    public interface StateListener {
        void onEndpointChanged(String ip, int port);
    }
    private StateListener stateListener;

    /** Local binder for in-process binding from Activities. */
    public class LocalBinder extends Binder {
        public AdbPortService getService() {
            return AdbPortService.this;
        }
    }

    /** Returns active service instance if running. */
    public static AdbPortService getInstance() {
        return sInstance;
    }

    @Override
    public void onCreate() {
        super.onCreate();
        sInstance = this;
        notificationManager = (NotificationManager) getSystemService(NOTIFICATION_SERVICE);
        createSilentNotificationChannel();

        Notification silentNotif = buildSilentNotification();
        if (Build.VERSION.SDK_INT >= 34) {
            startForeground(NOTIF_ID, silentNotif, ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE);
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(NOTIF_ID, silentNotif, ServiceInfo.FOREGROUND_SERVICE_TYPE_MANIFEST);
        } else {
            startForeground(NOTIF_ID, silentNotif);
        }

        bleServer = new BleAdbServer(this);
        bleServer.setProbeListener(() -> {
            Log.i(TAG, "Mac probe received. Handling wake & endpoint verification...");
            handleMacProbe();
        });

        bleServer.startListeningForProbes();
        registerSettingsObserver();
        refreshEndpointAsync(false);

        // Start BLE Clipboard GATT Server and Monitor
        bleClipboardServer = new BleClipboardServer(this, clipboardHistory);
        bleClipboardServer.setClipReceivedListener(text -> {
            if (clipboardMonitor != null) {
                clipboardMonitor.setClipboardText(text);
            }
        });
        bleClipboardServer.start();

        clipboardMonitor = new ClipboardMonitor(this, clipboardHistory);
        clipboardMonitor.setListener(item -> {
            if (bleClipboardServer != null) {
                bleClipboardServer.notifyNewClip(item);
            }
        });
        clipboardMonitor.start();
    }

    private void createSilentNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            NotificationChannel channel = new NotificationChannel(
                    CHANNEL_ID,
                    "Silent Service",
                    NotificationManager.IMPORTANCE_MIN
            );
            channel.setDescription("Background monitor");
            channel.setShowBadge(false);
            channel.enableLights(false);
            channel.enableVibration(false);
            channel.setSound(null, null);
            notificationManager.createNotificationChannel(channel);
        }
    }

    private Notification buildSilentNotification() {
        Notification.Builder builder;
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            builder = new Notification.Builder(this, CHANNEL_ID);
        } else {
            builder = new Notification.Builder(this);
        }

        return builder
                .setSmallIcon(R.drawable.ic_adb)
                .setContentTitle("")
                .setContentText("")
                .setOngoing(true)
                .setPriority(Notification.PRIORITY_MIN)
                .build();
    }

    private void registerSettingsObserver() {
        Uri adbWifiUri = Settings.Global.getUriFor("adb_wifi_enabled");
        settingsObserver = new ContentObserver(handler) {
            @Override
            public void onChange(boolean selfChange, Uri uri) {
                super.onChange(selfChange, uri);
                Log.i(TAG, "adb_wifi_enabled changed! Triggering check...");
                refreshEndpointAsync(false);
            }
        };

        if (adbWifiUri != null) {
            getContentResolver().registerContentObserver(adbWifiUri, false, settingsObserver);
        }
    }

    private void handleMacProbe() {
        if (!isHandlingProbe.compareAndSet(false, true)) {
            // Drop redundant probe packets while already resolving endpoint
            return;
        }

        new Thread(() -> {
            try {
                int isAdbWifiOn = Settings.Global.getInt(getContentResolver(), "adb_wifi_enabled", 0);
                Log.i(TAG, "Mac probe check: adb_wifi_enabled=" + isAdbWifiOn + ", currentPort=" + currentPort);
                if (isAdbWifiOn == 0 || currentPort <= 0) {
                    Log.i(TAG, "WADB disabled or port inactive. Running: settings put global adb_wifi_enabled 1 via Shizuku");
                    enableAdbWifiViaShizuku();
                }

                // Wait/poll for active port
                String ip = getLocalWifiIp();
                int port = 0;
                for (int i = 0; i < 15; i++) {
                    port = queryAdbPortViaShizuku();
                    if (port > 0) break;
                    try {
                        Thread.sleep(300);
                    } catch (InterruptedException ignored) {}
                }

                final int finalPort = port;
                final String finalIp = ip;
                final boolean finalAdbWifiActive = (finalPort > 0);

                handler.post(() -> {
                    currentIp = finalIp;
                    currentPort = finalPort;
                    isAdbWifiActive = finalAdbWifiActive;

                    if (bleServer != null) {
                        bleServer.setEndpoint(currentIp, currentPort);
                        if (currentPort > 0) {
                            Log.i(TAG, "Broadcasting active WADB endpoint: " + currentIp + ":" + currentPort);
                            bleServer.burstAdvertise(5000);
                        } else {
                            Log.w(TAG, "ADB port still inactive after wake attempt");
                        }
                    }

                    if (stateListener != null) {
                        stateListener.onEndpointChanged(currentIp, currentPort);
                    }
                    AdbTileService.requestListeningState(AdbPortService.this);
                });
            } finally {
                // Cooldown: throttle probe bursts to at most once per 2 seconds
                handler.postDelayed(() -> isHandlingProbe.set(false), 2000);
            }
        }).start();
    }

    private void enableAdbWifiViaShizuku() {
        if (!Shizuku.pingBinder()) {
            Log.e(TAG, "Shizuku not running, cannot enable adb_wifi");
            return;
        }
        try {
            IShizukuService service = IShizukuService.Stub.asInterface(Shizuku.getBinder());
            if (service == null) {
                Log.e(TAG, "IShizukuService binder is null");
                return;
            }
            IRemoteProcess process = service.newProcess(
                    new String[]{"sh", "-c", "settings put global adb_wifi_enabled 1"},
                    null, null
            );
            int exitCode = process.waitFor();
            Log.i(TAG, "Executed settings put global adb_wifi_enabled 1 (exit code: " + exitCode + ")");
        } catch (Throwable t) {
            Log.e(TAG, "Error enabling adb_wifi via Shizuku", t);
        }
    }

    /**
     * Refreshes the local WiFi IP and checks wireless ADB port asynchronously.
     *
     * @param triggerBurst True to trigger an immediate 5-second BLE advertisement burst if port > 0
     */
    public void refreshEndpointAsync(boolean triggerBurst) {
        new Thread(() -> {
            int isAdbWifiOn = Settings.Global.getInt(getContentResolver(), "adb_wifi_enabled", 0);
            String ip = getLocalWifiIp();
            int port = 0;

            if (isAdbWifiOn == 1) {
                for (int i = 0; i < 10; i++) {
                    port = queryAdbPortViaShizuku();
                    if (port > 0) break;
                    try {
                        Thread.sleep(400);
                    } catch (InterruptedException ignored) {}
                }
            }

            final int finalPort = port;
            final String finalIp = ip;
            final boolean finalAdbWifiActive = (isAdbWifiOn == 1 && finalPort > 0);

            handler.post(() -> {
                currentIp = finalIp;
                currentPort = finalPort;
                isAdbWifiActive = finalAdbWifiActive;

                if (bleServer != null) {
                    bleServer.setEndpoint(currentIp, currentPort);
                    if (triggerBurst && currentPort > 0) {
                        bleServer.burstAdvertise(5000);
                    }
                }

                if (stateListener != null) {
                    stateListener.onEndpointChanged(currentIp, currentPort);
                }

                AdbTileService.requestListeningState(AdbPortService.this);
            });
        }).start();
    }

    /**
     * Broadcasts an immediate 5-second BLE response beacon with the current endpoint.
     */
    public void burstBeaconNow() {
        if (bleServer != null) {
            bleServer.setEndpoint(currentIp, currentPort);
            bleServer.burstAdvertise(5000);
        }
    }

    public void setStateListener(StateListener listener) {
        this.stateListener = listener;
        if (listener != null) {
            listener.onEndpointChanged(currentIp, currentPort);
        }
    }

    public int getCurrentPort() {
        return currentPort;
    }

    public String getCurrentIp() {
        return currentIp;
    }

    public boolean isAdbWifiActive() {
        return isAdbWifiActive;
    }

    public ClipboardHistory getClipboardHistory() {
        return clipboardHistory;
    }

    public ClipboardMonitor getClipboardMonitor() {
        return clipboardMonitor;
    }

    private String getLocalWifiIp() {
        try {
            Enumeration<NetworkInterface> en = NetworkInterface.getNetworkInterfaces();
            if (en != null) {
                while (en.hasMoreElements()) {
                    NetworkInterface intf = en.nextElement();
                    if (intf.getName().startsWith("wlan") || intf.getName().startsWith("swlan")) {
                        Enumeration<InetAddress> enumIpAddr = intf.getInetAddresses();
                        if (enumIpAddr != null) {
                            while (enumIpAddr.hasMoreElements()) {
                                InetAddress inetAddress = enumIpAddr.nextElement();
                                if (!inetAddress.isLoopbackAddress() && inetAddress instanceof Inet4Address) {
                                    return inetAddress.getHostAddress();
                                }
                            }
                        }
                    }
                }
            }
        } catch (Exception e) {
            Log.w(TAG, "Failed to get WiFi IP", e);
        }
        return "0.0.0.0";
    }

    private int queryAdbPortViaShizuku() {
        if (!Shizuku.pingBinder()) {
            return 0;
        }

        try {
            IShizukuService service = IShizukuService.Stub.asInterface(Shizuku.getBinder());
            if (service == null) return 0;

            IRemoteProcess process = service.newProcess(
                    new String[]{"sh", "-c", "cat /proc/net/tcp6 | grep ' 0A ' | grep ' 2000 '"},
                    null, null
            );

            BufferedReader reader = new BufferedReader(new InputStreamReader(new FileInputStream(process.getInputStream().getFileDescriptor())));
            String line;
            while ((line = reader.readLine()) != null) {
                line = line.trim();
                String[] parts = line.split("\\s+");
                if (parts.length >= 2) {
                    String localAddr = parts[1];
                    String[] addrParts = localAddr.split(":");
                    if (addrParts.length == 2) {
                        int port = Integer.parseInt(addrParts[1], 16);
                        if (port != 51114 && port > 1024) {
                            reader.close();
                            return port;
                        }
                    }
                }
            }
            reader.close();
        } catch (Throwable t) {
            Log.e(TAG, "Error querying Shizuku", t);
        }
        return 0;
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        if (intent != null && "BURST".equals(intent.getAction())) {
            refreshEndpointAsync(true);
        } else if (intent != null && "SET_CLIP".equals(intent.getAction())) {
            String text = intent.getStringExtra("text");
            ClipboardManager cm = (ClipboardManager) getSystemService(CLIPBOARD_SERVICE);
            if (cm != null && text != null) {
                cm.setPrimaryClip(ClipData.newPlainText("text", text));
            }
        } else {
            refreshEndpointAsync(false);
        }
        return START_STICKY;
    }

    @Override
    public void onDestroy() {
        sInstance = null;
        if (settingsObserver != null) {
            getContentResolver().unregisterContentObserver(settingsObserver);
        }
        if (clipboardMonitor != null) {
            clipboardMonitor.stop();
        }
        if (bleClipboardServer != null) {
            bleClipboardServer.stop();
        }
        if (bleServer != null) {
            bleServer.stopAll();
        }
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return new LocalBinder();
    }
}
