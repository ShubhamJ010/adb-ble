package in.sj010.adbble.service;

import in.sj010.adbble.FileOps;

import in.sj010.adbble.IdlePool;
import in.sj010.adbble.R;
import in.sj010.adbble.adb.AdbWifi;
import in.sj010.adbble.adb.ShizukuShell;
import in.sj010.adbble.ble.BleAdbServer;
import in.sj010.adbble.ble.BleAdbSettings;
import in.sj010.adbble.ble.BleClipboardServer;
import in.sj010.adbble.clipboard.ClipItem;
import in.sj010.adbble.clipboard.ClipboardEchoGuard;
import in.sj010.adbble.clipboard.ClipboardHistory;
import in.sj010.adbble.clipboard.ClipboardMonitor;
import in.sj010.adbble.clipboard.ClipboardSyncActivity;
import in.sj010.adbble.notify.AdbPortNotifications;
import in.sj010.adbble.notify.HandoverNotifications;
import in.sj010.adbble.notify.MacMediaNotifier;
import in.sj010.adbble.notify.NotificationForwarder;
import in.sj010.adbble.protocol.CborCodec;
import in.sj010.adbble.transfer.AssetStore;
import in.sj010.adbble.transfer.ClipImageServer;
import in.sj010.adbble.transfer.FsServer;
import in.sj010.adbble.transfer.HttpAuth;
import in.sj010.adbble.transfer.L2capAssetServer;
import in.sj010.adbble.transfer.ShareStore;
import in.sj010.adbble.transfer.TransferRoutes;
import in.sj010.adbble.usage.UsageTracker;

import android.app.AlarmManager;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothDevice;
import android.content.BroadcastReceiver;
import android.content.ClipData;
import android.media.AudioManager;
import android.view.KeyEvent;
import android.content.ClipboardManager;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.PackageManager;
import android.content.pm.ServiceInfo;
import android.database.ContentObserver;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkRequest;
import android.net.Uri;
import android.os.Binder;
import android.os.Build;
import android.os.Environment;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.os.SystemClock;
import android.provider.Settings;
import android.util.Log;
import android.widget.Toast;

import java.io.File;
import java.io.InputStream;
import java.util.ArrayList;
import java.util.List;
import java.util.Set;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.atomic.AtomicLong;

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
abstract class AdbBleServiceScrcpySetup extends AdbBleServiceNotifHandler {
    void setScrcpyLive(boolean live) {
        boolean wasLive = isScrcpyLive;
        isScrcpyLive = live;
        if (wasLive && !live) {
            handler.post(this::pausePhoneMedia);
        }
    }
    void verifyPairToken(byte[] payload) {
        byte[] received = new byte[payload.length - 1];
        System.arraycopy(payload, 1, received, 0, received.length);
        // Remember the proof for this connection so an in-flight ADB write
        // that lands right after 0x07 still pairs without requiring a reconnect.
        pendingPairProof = received;
        byte[] expected = storedPairTokenBytes;
        if (expected == null) {
            Log.w(TAG, "Pair proof staged: no token stored on this Android yet");
            return;
        }
        macPaired = java.security.MessageDigest.isEqual(expected, received);
        Log.i(TAG, macPaired ? "Mac paired" : "Pair token rejected");
    }
    static String readProcessFile(String path) {
        try {
            byte[] bytes = java.nio.file.Files.readAllBytes(java.nio.file.Paths.get(path));
            return new String(bytes, java.nio.charset.StandardCharsets.UTF_8);
        } catch (Throwable ignored) {
            return "";
        } finally {
            try {
                java.nio.file.Files.deleteIfExists(java.nio.file.Paths.get(path));
            } catch (Throwable ignored) {
            }
        }
    }
    /**
     * CB04 0x0B: install an APK the transfer layer just PUT under /Download,
     * with Shizuku `pm install` — no adb transport involved, so this also
     * works while the phone dozes (the FsServer wake already proved the
     * radio path). Runs on ioExecutor, never the BLE thread; a Mac-staged
     * temp copy is deleted either way, a shared APK stays put, and the
     * Mac gets one reply frame.
     */
    private static final class InstallOutcome {
        boolean ok;
        String error;
    }
    void installApkFromTransfer(byte[] payload) {
        ioExecutor.execute(() -> runTransferInstall(payload));
    }
    private void runTransferInstall(byte[] payload) {
        boolean ok = false;
        String error = null;
        java.io.File apkFile = null;
        try {
            apkFile = resolveTransferApk(payload);
            InstallOutcome outcome = runPmInstall(apkFile);
            ok = outcome.ok;
            error = outcome.error;
        } catch (Throwable t) {
            Log.w(TAG, "transfer install failed", t);
            error = t.getMessage() != null ? t.getMessage() : "install failed";
        } finally {
            // Only Mac-staged temp copies are consumed; an APK the
            // user shared into Download stays where they put it.
            if (apkFile != null && apkFile.getName().startsWith("adbble-install-")) {
                FileOps.delete(apkFile);
            }
        }
        Log.i(TAG, "transfer install · ok=" + ok + (error != null ? " · " + error : ""));
        if (bleClipboardServer != null) bleClipboardServer.notifyInstallResult(ok, error);
    }
    private java.io.File resolveTransferApk(byte[] payload) throws Exception {
        String rel = new String(payload, 1, payload.length - 1,
                java.nio.charset.StandardCharsets.UTF_8);
        if (!rel.startsWith("Download/") || !rel.endsWith(".apk")
                || rel.contains("..") || !rel.matches("[A-Za-z0-9._/-]+")) {
            throw new IllegalArgumentException("bad install path");
        }
        java.io.File apkFile = new java.io.File(Environment.getExternalStorageDirectory(), rel);
        String root = Environment.getExternalStorageDirectory().getCanonicalPath();
        if (!apkFile.getCanonicalPath().startsWith(root + java.io.File.separator)
                || !apkFile.isFile()) {
            throw new IllegalArgumentException("install file not found");
        }
        return apkFile;
    }
    private InstallOutcome runPmInstall(java.io.File apkFile) throws Exception {
        InstallOutcome outcome = new InstallOutcome();
        if (!Shizuku.pingBinder()) {
            outcome.error = "Shizuku not running";
            return outcome;
        }
        // system_server cannot read /sdcard (FUSE) files, so
        // stage the APK under /data/local/tmp where pm can.
        // Output goes to a file, not the process pipes:
        // Shizuku pipe reads proved lossy (SIGPIPE deaths).
        String stagingDir = "/data" + java.io.File.separator
                + "local" + java.io.File.separator + "tmp";
        String tmp = stagingDir + "/adbble-install.apk";
        String outFile = stagingDir + "/adbble-pm.out";
        String cmd = "cp '" + apkFile.getAbsolutePath() + "' " + tmp
                + " && pm install -r -g " + tmp
                + " > " + outFile + " 2>&1"
                + "; ec=$?; rm -f " + tmp + "; exit $ec";
        Integer code = ShizukuShell.exec(cmd, 120);
        String combined = readProcessFile(outFile).trim();
        outcome.ok = combined.contains("Success");
        if (!outcome.ok) outcome.error = installError(combined, code);
        return outcome;
    }
    private static String installError(String combined, Integer code) {
        String last = "";
        for (String line : combined.split("\n")) {
            String trimmed = line.trim();
            if (!trimmed.isEmpty()) last = trimmed;
        }
        return last.isEmpty() ? "pm install failed (" + code + ")" : last;
    }
    /** One tap to the system's All files access screen. No polling, no receiver. */
    void promptFilesAccess() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return;
        Intent intent = new Intent(Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                Uri.parse("package:" + getPackageName()));
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        PendingIntent pi = PendingIntent.getActivity(this, 105, intent,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        Notification notif = new Notification.Builder(this, CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_ble_only)
                .setContentTitle("Android storage")
                .setContentText("Allow all files access so your Mac can mount storage")
                .setContentIntent(pi)
                .setAutoCancel(true)
                .setPriority(Notification.PRIORITY_LOW)
                .build();
        notificationManager.notify(FS_NOTIF_ID, notif);
    }
    /**
     * Opens or closes the storage file server off the BLE thread. Started only
     * on a Mac mount request, so an unmounted Android has no extra port or thread.
     */
    void handleStorageCommand(byte opcode) {
        ioExecutor.execute(() -> {
            if (opcode == FS_OP_STOP) {
                if (fsServer != null) fsServer.stop();
                if (bleClipboardServer != null) bleClipboardServer.notifyFsResult(0, "0.0.0.0");
                return;
            }
            if (!Environment.isExternalStorageManager()) {
                Log.w(TAG, "storage mount requested without All files access");
                promptFilesAccess();
                if (bleClipboardServer != null) bleClipboardServer.notifyFsResult(0, "0.0.0.0");
                return;
            }
            if (fsServer == null) return;
            int port = fsServer.start();
            Log.i(TAG, "storage mount request: port=" + port + " ip=" + fsServer.getIp());
            if (bleClipboardServer != null) bleClipboardServer.notifyFsResult(port, fsServer.getIp());
        });
    }
    /** Tells the Mac how many shares wait; 0 clears its ghost rows. */
    void notifyShareManifest() {
        if (bleClipboardServer == null) return;
        bleClipboardServer.notifyShareAvailable(shareStore != null ? shareStore.count() : 0);
    }
    public void postHandoverNotification(String body) {
        if (handoverNotifications != null) {
            handoverNotifications.postText(body, macDeviceName);
        }
    }
}
