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
abstract class AdbBleServicePackageInstall extends AdbBleServiceShizukuInit {
    /**
     * Confirms an install the Mac just pushed: the on-demand ADB session is
     * invisible on the phone, so PACKAGE_ADDED/REPLACED posts the banner.
     * Only shell-installed (adb) packages notify — Play and manual
     * installer-UI installs already confirm themselves. No polling: the
     * system sends this broadcast exactly once per completed install.
     */
    void registerPackageInstallReceiver() {
        packageInstallReceiver = new BroadcastReceiver() {
            @Override
            public void onReceive(Context context, Intent intent) {
                handlePackageInstallBroadcast(intent);
            }
        };
        IntentFilter filter = new IntentFilter();
        filter.addAction(Intent.ACTION_PACKAGE_ADDED);
        filter.addAction(Intent.ACTION_PACKAGE_REPLACED);
        filter.addAction(Intent.ACTION_PACKAGE_REMOVED);
        filter.addDataScheme("package");
        registerNotExported(packageInstallReceiver, filter);
    }
    private void handlePackageInstallBroadcast(Intent intent) {
        if (intent == null || intent.getData() == null) return;
        String pkg = intent.getData().getSchemeSpecificPart();
        if (pkg == null || pkg.isEmpty() || pkg.equals(getPackageName())) return;
        boolean isRemove = Intent.ACTION_PACKAGE_REMOVED.equals(intent.getAction());
        boolean isReplacing = intent.getBooleanExtra(Intent.EXTRA_REPLACING, false);
        if (assetStore != null && !(isRemove && isReplacing)) {
            assetStore.invalidateAppList();
        }
        if (isRemove) return;
        String installer = resolveInstaller(pkg);
        // Shizuku/adb pm installs record a null or shell installer;
        // Play and installer-UI installs name their package.
        if (installer != null && !"com.android.shell".equals(installer)) return;
        boolean replacing = Intent.ACTION_PACKAGE_REPLACED.equals(intent.getAction()) || isReplacing;
        notifyInstalled(pkg, replacing);
    }
    private String resolveInstaller(String pkg) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                return getPackageManager().getInstallSourceInfo(pkg).getInstallingPackageName();
            }
            return getPackageManager().getInstallerPackageName(pkg);
        } catch (Throwable ignored) {
            return null;
        }
    }
    private void notifyInstalled(String pkg, boolean replacing) {
        String label = pkg;
        try {
            label = String.valueOf(getPackageManager().getApplicationLabel(
                    getPackageManager().getApplicationInfo(pkg, 0)));
        } catch (Throwable ignored) {
        }
        Log.i(TAG, "install completed · " + pkg);
        if (handoverNotifications != null) {
            handoverNotifications.postInstalled(label, replacing, pkg, macDeviceName);
        }
    }
    void handleBluetoothStateChange(int state) {
        switch (state) {
            case BluetoothAdapter.STATE_TURNING_OFF:
            case BluetoothAdapter.STATE_OFF:
                Log.i(TAG, "Bluetooth disabled: tearing down BLE & GATT servers");
                isMacConnected = false;
                macPaired = false;
                pendingPairProof = null;
                isMacAdbConnected = false;
                setScrcpyLive(false);
                notifForwardingRequested = false;
                offlineClipGuardUntilMs = 0L;
                NotificationForwarder nf = NotificationForwarder.getInstance();
                if (nf != null) {
                    nf.setForwardingEnabled(false);
                }
                if (telemetryMonitor != null) {
                    telemetryMonitor.stop();
                }
                if (clipboardMonitor != null) {
                    clipboardMonitor.setMacConnected(false);
                }
                if (l2capAssetServer != null) {
                    l2capAssetServer.stop();
                }
                syncImageServerState();
                handler.removeCallbacks(reinitBleRunnable);
                if (bleServer != null) {
                    bleServer.stopAll();
                }
                if (bleClipboardServer != null) {
                    bleClipboardServer.stop();
                }
                refreshSilentNotification();
                AdbTileService.requestListeningState(this);
                break;

            case BluetoothAdapter.STATE_ON:
                Log.i(TAG, "Bluetooth enabled: scheduling BLE & GATT re-init");
                handler.removeCallbacks(reinitBleRunnable);
                handler.postDelayed(reinitBleRunnable, 800);
                break;
            default:
                break;
        }
    }
    void registerBluetoothReceiver() {
        bluetoothReceiver = new BroadcastReceiver() {
            @Override
            public void onReceive(Context context, Intent intent) {
                if (intent == null) return;
                String action = intent.getAction();
                if (BluetoothAdapter.ACTION_STATE_CHANGED.equals(action)) {
                    int state = intent.getIntExtra(BluetoothAdapter.EXTRA_STATE, BluetoothAdapter.ERROR);
                    handleBluetoothStateChange(state);
                } else if ("in.sj010.adbble.PUSH_CLIP".equals(action)) {
                    String clipText = intent.getStringExtra("text");
                    if (clipText != null && !clipText.isEmpty()) {
                        ClipItem item = clipboardHistory.pushText(
                                clipText, ClipItem.ORIGIN_TILE, null);
                        if (item != null && bleClipboardServer != null) {
                            bleClipboardServer.notifyNewClip(item);
                        }
                    }
                }
            }
        };
        IntentFilter filter = new IntentFilter(BluetoothAdapter.ACTION_STATE_CHANGED);
        filter.addAction("in.sj010.adbble.PUSH_CLIP");
        registerNotExported(bluetoothReceiver, filter);
    }
    void initBeaconsAndReceivers() {
        bleServer = new BleAdbServer(this);
        bleServer.setHighTxPower(BleAdbSettings.isHighTxPowerEnabled(this));
        bleServer.startPassiveBeacon();
        registerSettingsObserver();
        registerBluetoothReceiver();
        registerPackageInstallReceiver();
        registerWifiMonitor();
    }
    @Override
    public void onCreate() {
        super.onCreate();
        if (!initCore()) return;
        initBeaconsAndReceivers();
        initClipboardServer();
        initClipboardMonitor();
    }
    public boolean isMacConnected() {
        return isMacConnected;
    }
    /** Mac computer name, learned from the GATT name handshake or cached device alias. */
    public String getMacDeviceName() {
        return macDeviceName;
    }
    void clearManualClipSyncHint() {
        if (clipSyncHint == null) return;
        clipSyncHint = null;
        refreshSilentNotification();
    }
}
