package in.sj010.adbble.adb;

import android.content.Context;
import android.content.pm.PackageManager;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.provider.Settings;
import android.util.Log;

import in.sj010.adbble.transfer.LanAddress;

import rikka.shizuku.Shizuku;

public final class AdbWifi {
    private static final String TAG = "AdbWifi";
    private static final long SHIZUKU_CMD_TIMEOUT_SEC = 5L;
    public static final byte STATUS_ACTIVE = 0x01;
    public static final byte STATUS_READY = 0x02;
    public static final byte STATUS_NO_SHIZUKU_APP = 0x03;
    public static final byte STATUS_SHIZUKU_STOPPED = 0x04;
    public static final byte STATUS_SHIZUKU_NO_PERM = 0x05;
    public static final byte STATUS_NO_WIFI = 0x06;
    public static final byte STATUS_ERROR = 0x07;

    public static final class Snapshot {
        public final byte status;
        public final String ip;
        public final int port;

        public Snapshot(byte status, String ip, int port) {
            this.status = status;
            this.ip = ip != null ? ip : "0.0.0.0";
            this.port = port;
        }

        public boolean isActive() {
            return status == STATUS_ACTIVE && port > 0 && !"0.0.0.0".equals(ip);
        }
    }

    private final Context context;

    public AdbWifi(Context context) {
        this.context = context;
    }

    public boolean hasRecognizedShizukuManager() {
        PackageManager pm = context.getPackageManager();
        for (String packageName : ShizukuPackageIndex.PACKAGES) {
            try {
                pm.getPackageInfo(packageName, 0);
                return true;
            } catch (PackageManager.NameNotFoundException ignored) {
                // Try the next supported manager package.
            } catch (Throwable t) {
                Log.w(TAG, "Shizuku package check failed for " + packageName, t);
                return false;
            }
        }
        try {
            for (android.content.pm.PackageInfo pkg : pm.getInstalledPackages(0)) {
                String name = pkg.packageName;
                if (name == null) {
                    continue;
                }
                for (String prefix : ShizukuPackageIndex.PACKAGES) {
                    if (name.equals(prefix) || name.startsWith(prefix + ".")) {
                        return true;
                    }
                }
            }
        } catch (Throwable t) {
            Log.w(TAG, "Shizuku prefix package scan failed", t);
        }
        return false;
    }

    public Snapshot resolveSnapshot(boolean queryActivePort) {
        String ip = getLocalWifiIp();
        if (!Shizuku.pingBinder()) {
            return new Snapshot(
                    hasRecognizedShizukuManager() ? STATUS_SHIZUKU_STOPPED : STATUS_NO_SHIZUKU_APP,
                    ip,
                    0
            );
        }
        if (!isShizukuPermitted()) {
            return new Snapshot(STATUS_SHIZUKU_NO_PERM, ip, 0);
        }
        if ("0.0.0.0".equals(ip) || !hasActiveWifiTransport()) {
            return new Snapshot(STATUS_NO_WIFI, "0.0.0.0", 0);
        }
        int isAdbWifiOn = Settings.Global.getInt(context.getContentResolver(), "adb_wifi_enabled", 0);
        if (isAdbWifiOn != 1) {
            return new Snapshot(STATUS_READY, ip, 0);
        }
        if (!queryActivePort) {
            return new Snapshot(STATUS_READY, ip, 0);
        }
        int port = queryAdbPortViaShizuku();
        return port > 0
                ? new Snapshot(STATUS_ACTIVE, ip, port)
                : new Snapshot(STATUS_READY, ip, 0);
    }

    public String getLocalWifiIp() {
        String ip = LanAddress.wifiIpv4(context);
        return ip != null ? ip : "0.0.0.0";
    }

    public int queryAdbPortViaShizuku() {
        String output = runShizukuShell(AdbPortResolver.PORT_QUERY_CMD);
        return AdbPortResolver.resolve(output);
    }

    /** Polls Shizuku for the wireless ADB port; 0 when it never appears or interrupted. */
    public int awaitAdbPort(int attempts, long delayMs) {
        if (attempts <= 0) {
            return 0;
        }
        for (int i = 0; i < attempts; i++) {
            int port = queryAdbPortViaShizuku();
            if (port > 0 || i == attempts - 1) {
                return port;
            }
            try {
                Thread.sleep(delayMs);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                return 0;
            }
        }
        return 0;
    }

    public boolean hasActiveWifiTransport() {
        try {
            ConnectivityManager cm = (ConnectivityManager) context.getSystemService(Context.CONNECTIVITY_SERVICE);
            if (cm == null) return !"0.0.0.0".equals(getLocalWifiIp());
            Network active = cm.getActiveNetwork();
            if (active != null) {
                NetworkCapabilities caps = cm.getNetworkCapabilities(active);
                if (caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) {
                    return true;
                }
            }
            for (Network net : cm.getAllNetworks()) {
                NetworkCapabilities caps = cm.getNetworkCapabilities(net);
                if (caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) {
                    return true;
                }
            }
        } catch (Throwable t) {
            Log.w(TAG, "Wi-Fi transport check failed", t);
        }
        return false;
    }

    public void enableAdbWifiViaShizuku() {
        if (!isShizukuReady()) {
            Log.w(TAG, "Shizuku unavailable or unauthorized, cannot enable adb_wifi");
            return;
        }
        int currentVal = Settings.Global.getInt(context.getContentResolver(), "adb_wifi_enabled", 0);
        String shellCmd = (currentVal == 1 && queryAdbPortViaShizuku() == 0)
                ? "settings put global adb_wifi_enabled 0; sleep 0.3; settings put global adb_wifi_enabled 1"
                : "settings put global adb_wifi_enabled 1";
        Integer exitCode = ShizukuShell.exec(shellCmd);
        Log.i(TAG, "Executed '" + shellCmd + "' (exit code: " + exitCode + ")");
    }

    /** Grants POST_NOTIFICATIONS via shell so handover banners surface on Android 13+. Blocking; call off-main. */
    public void grantPostNotifications() {
        if (!isShizukuReady()) {
            Log.w(TAG, "Shizuku unavailable or unauthorized, cannot grant POST_NOTIFICATIONS");
            return;
        }
        String cmd = "pm grant " + context.getPackageName() + " android.permission.POST_NOTIFICATIONS";
        Integer exitCode = ShizukuShell.exec(cmd);
        Log.i(TAG, "Granted POST_NOTIFICATIONS via Shizuku (exit code: " + exitCode + ")");
    }

    /** Grants notification-listener, usage-stats, overlay, contacts/phone/call perms via shell. Blocking. */
    public boolean grantNotifAndUsagePermissions(String pkg, String comp) {
        String cmd = "appops set " + pkg + " GET_USAGE_STATS allow; "
                + "appops set " + pkg + " SYSTEM_ALERT_WINDOW allow; "
                + "cmd notification allow_listener " + comp + "; "
                + "pm grant " + pkg + " android.permission.READ_CONTACTS; "
                + "pm grant " + pkg + " android.permission.READ_CALL_LOG; "
                + "pm grant " + pkg + " android.permission.READ_PHONE_STATE; "
                + "pm grant " + pkg + " android.permission.ANSWER_PHONE_CALLS";
        boolean granted = ShizukuShell.exec(cmd) != null;
        if (granted) {
            Log.i(TAG, "Granted notification & usage permissions via Shizuku");
        }
        return granted;
    }

    public void disableAdbWifiViaShizuku() {
        if (!isShizukuReady()) {
            return;
        }
        Integer exitCode = ShizukuShell.exec("settings put global adb_wifi_enabled 0");
        Log.i(TAG, "Disabled adb_wifi (exit code: " + exitCode + ")");
    }

    private boolean isShizukuPermitted() {
        try {
            return Shizuku.checkSelfPermission() == PackageManager.PERMISSION_GRANTED;
        } catch (Throwable t) {
            Log.w(TAG, "Shizuku permission check failed", t);
            return false;
        }
    }

    private boolean isShizukuReady() {
        try {
            return Shizuku.pingBinder() && isShizukuPermitted();
        } catch (Throwable t) {
            Log.w(TAG, "Shizuku readiness check failed", t);
            return false;
        }
    }

    private String runShizukuShell(String shellCmd) {
        if (!isShizukuReady()) {
            return null;
        }
        StringBuilder out = new StringBuilder();
        Integer exitCode = ShizukuShell.exec(shellCmd, SHIZUKU_CMD_TIMEOUT_SEC, true, out);
        return exitCode != null ? out.toString() : null;
    }
}
