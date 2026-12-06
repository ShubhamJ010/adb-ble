package in.sj010.adbble.adb;

import android.content.Context;
import android.content.pm.PackageManager;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.os.ParcelFileDescriptor;
import android.provider.Settings;
import android.util.Log;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.TimeUnit;

import in.sj010.adbble.transfer.LanAddress;

import moe.shizuku.server.IRemoteProcess;
import moe.shizuku.server.IShizukuService;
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
        for (String packageName : ShizukuPackageIndex.PACKAGES) {
            try {
                context.getPackageManager().getPackageInfo(packageName, 0);
                return true;
            } catch (PackageManager.NameNotFoundException ignored) {
                // Try the next supported manager package.
            } catch (Throwable t) {
                Log.w(TAG, "Shizuku package check failed for " + packageName, t);
                return false;
            }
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
        Integer exitCode = execShizuku(shellCmd, false, null);
        Log.i(TAG, "Executed '" + shellCmd + "' (exit code: " + exitCode + ")");
    }

    public void disableAdbWifiViaShizuku() {
        if (!isShizukuReady()) {
            return;
        }
        Integer exitCode = execShizuku("settings put global adb_wifi_enabled 0", false, null);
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
        Integer exitCode = execShizuku(shellCmd, true, out);
        return exitCode != null ? out.toString() : null;
    }

    private Integer execShizuku(String shellCmd, boolean captureOutput, StringBuilder outBuf) {
        IRemoteProcess process = null;
        try {
            IShizukuService service = IShizukuService.Stub.asInterface(Shizuku.getBinder());
            if (service == null) {
                Log.w(TAG, "IShizukuService binder is null");
                return null;
            }
            process = service.newProcess(new String[]{"sh", "-c", shellCmd}, null, null);
            closeQuietly(process.getOutputStream());
            closeQuietly(process.getErrorStream());

            if (captureOutput && outBuf != null) {
                try (InputStream in = new ParcelFileDescriptor.AutoCloseInputStream(process.getInputStream())) {
                    outBuf.append(readAllUtf8(in));
                }
            } else {
                closeQuietly(process.getInputStream());
            }

            if (!process.waitForTimeout(SHIZUKU_CMD_TIMEOUT_SEC, TimeUnit.SECONDS.name())) {
                Log.w(TAG, "Shizuku command timed out: " + shellCmd);
                return null;
            }
            return process.exitValue();
        } catch (Throwable t) {
            Log.e(TAG, "Error running Shizuku command", t);
            return null;
        } finally {
            if (process != null) {
                try {
                    process.destroy();
                } catch (Throwable ignored) {
                }
            }
        }
    }

    private static String readAllUtf8(InputStream in) throws IOException {
        ByteArrayOutputStream baos = new ByteArrayOutputStream();
        byte[] buf = new byte[4096];
        int n;
        while ((n = in.read(buf)) != -1) {
            baos.write(buf, 0, n);
        }
        return new String(baos.toByteArray(), StandardCharsets.UTF_8);
    }

    private static void closeQuietly(ParcelFileDescriptor pfd) {
        if (pfd != null) {
            try {
                pfd.close();
            } catch (IOException ignored) {
            }
        }
    }
}
