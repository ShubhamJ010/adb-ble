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
abstract class AdbBleServiceForwardingInit extends AdbBleServiceClipRoutes {
    void loadPairToken(android.content.SharedPreferences prefs) {
        String savedToken = prefs.getString(KEY_PAIR_TOKEN, null);
        if (savedToken != null && savedToken.matches(PAIR_TOKEN_PATTERN)) {
            storedPairToken = savedToken;
            storedPairTokenBytes = hexToBytes(savedToken);
        }
    }
    void handleNotifSubscription(boolean hasSubs) {
        if (!hasSubs) {
            notifForwardingRequested = false;
        }
        applyForwardingGate(true);
        syncImageServerState();
        if (hasSubs && isMacConnected) {
            usageTracker.refreshIfStale();
        }
    }
    void installTelemetryAndNotifListeners() {
        telemetryMonitor = new DeviceTelemetryMonitor(this);
        telemetryMonitor.setHeavyExecutor(ioExecutor);
        telemetryMonitor.setListener(payload -> {
            if (bleClipboardServer != null) {
                bleClipboardServer.notifyTelemetry(payload);
            }
        });
        bleClipboardServer.setTelemetryProvider(() -> telemetryMonitor.toCborBytes());
        bleClipboardServer.setTelemetrySubscriptionListener(device -> runOnIo(() -> {
            if (telemetryMonitor != null) {
                telemetryMonitor.emitForSubscriber();
            }
        }));
        bleClipboardServer.setNotifConfigProvider(this::buildNotifConfigCbor);
        bleClipboardServer.setNotifSubscriptionListener(this::handleNotifSubscription);
        bleClipboardServer.setNotifCommandListener((device, opcode, body) -> handleNotifCommand(opcode, body));
    }
    void restartPassiveBeaconIfEnabled() {
        if (bleServer == null) return;
        BluetoothAdapter bt = BluetoothAdapter.getDefaultAdapter();
        if (bt != null && bt.isEnabled()) {
            bleServer.startPassiveBeacon();
        }
    }
    void fireStagedHandoverIfFresh() {
        // Mac sleep / disconnected: hand the staged clip over if it is fresh (< 15 min).
        String staged = stagedMacHandoverClip;
        long clipAge = System.currentTimeMillis() - lastMacClipReceivedAt;
        if (staged != null && !stagedMacClipNotified && clipAge < 15 * 60 * 1000) {
            stagedMacClipNotified = true;
            handoverExecutor.execute(() -> postHandoverNotification(staged));
            Log.i(TAG, "Mac disconnected on sleep -> fired handover notification");
        }
    }
    void handleMacDisconnected() {
        isMacConnected = false;
        macPaired = false;
        pendingPairProof = null;
        isMacAdbConnected = false;
        setScrcpyLive(false);
        if (macMediaNotifier != null) macMediaNotifier.cancel();
        if (handoverNotifications != null) handoverNotifications.cancelStream();
        notifForwardingRequested = false;
        // Crash guard: a dropped Mac never leaves a file port open.
        if (fsServer != null) fsServer.stop();
        offlineClipGuardUntilMs = 0L;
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
        restartPassiveBeaconIfEnabled();
        fireStagedHandoverIfFresh();
        refreshSilentNotification();
        requestTileUpdateIfChanged();
    }
    void handleMacConnected(BluetoothDevice device) {
        isMacConnected = true;
        macPaired = false;
        pendingPairProof = null;
        String deviceName = null;
        try {
            deviceName = Build.VERSION.SDK_INT >= Build.VERSION_CODES.R
                    ? device.getAlias() : device.getName();
        } catch (SecurityException ignored) {}
        if (deviceName != null && !deviceName.trim().isEmpty()) {
            setMacDeviceName(deviceName);
        }
        stagedMacHandoverClip = null;
        if (bleServer != null) {
            // GATT link is active: stop 0xADB0 beacon advertising to save BLE radio power.
            bleServer.stopAdvertising();
        }
        if (telemetryMonitor != null) {
            telemetryMonitor.start();
        }
        if (clipboardMonitor != null) {
            clipboardMonitor.setMacConnected(true);
        }
        rehookClipboardMonitorIfNeeded();
        syncImageServerState();
        refreshEndpointAsync(true);
        // Mac awake & connected: clear any pending handover banners.
        if (handoverNotifications != null) {
            handoverNotifications.cancel();
        }
        Log.i(TAG, "Mac connected, cleared handover notification");
        refreshSilentNotification();
        requestTileUpdateIfChanged();
    }
}
