package in.sj010.adbble.service;

import in.sj010.adbble.ble.BleAdbServer;
import in.sj010.adbble.ble.BleClipboardServer;
import in.sj010.adbble.notify.HandoverNotifications;
import in.sj010.adbble.notify.NotificationForwarder;
import in.sj010.adbble.protocol.CborCodec;
import in.sj010.adbble.transfer.FsServer;
import in.sj010.adbble.usage.UsageTracker;

import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothDevice;
import android.content.Context;
import android.content.SharedPreferences;
import android.media.AudioManager;
import android.os.Build;
import android.os.Handler;
import android.util.Log;
import android.view.KeyEvent;

import java.util.LinkedHashMap;
import java.util.Map;
import java.util.concurrent.ExecutorService;

/** Owns link, pairing, handover staging, forwarding gate and media state. */
final class LinkController {
    private final Context context;
    private final Handler handler;
    private final ExecutorService handoverExecutor;
    private final LinkNotificationPresenter notifications;

    private ClipboardController clipboard;
    private TransferController transfer;
    private EndpointController endpoint;
    private TelemetryController telemetry;
    private SystemController system;

    volatile boolean isMacConnected = false;
    volatile boolean macPaired = false;
    volatile String storedPairToken = null;
    volatile byte[] storedPairTokenBytes = null;
    volatile byte[] pendingPairProof = null;
    volatile boolean isScrcpyLive = false;
    volatile String macDeviceName = null;
    volatile boolean notifForwardingRequested = false;
    volatile String stagedMacHandoverClip = null;
    volatile boolean stagedMacClipNotified = false;
    volatile long lastMacClipReceivedAt = 0;

    LinkController(Context context, Handler handler, ExecutorService handoverExecutor,
                   LinkNotificationPresenter notifications) {
        this.context = context;
        this.handler = handler;
        this.handoverExecutor = handoverExecutor;
        this.notifications = notifications;
    }

    void bind(ClipboardController clipboard, TransferController transfer, EndpointController endpoint,
              TelemetryController telemetry, SystemController system) {
        this.clipboard = clipboard;
        this.transfer = transfer;
        this.endpoint = endpoint;
        this.telemetry = telemetry;
        this.system = system;
    }

    boolean isMacConnected() {
        return isMacConnected;
    }

    String macDeviceName() {
        return macDeviceName;
    }

    String storedPairToken() {
        return storedPairToken;
    }

    byte[] pendingPairProof() {
        return pendingPairProof;
    }

    void storePairToken(String token, byte[] tokenBytes) {
        storedPairToken = token;
        storedPairTokenBytes = tokenBytes;
    }

    void setMacPaired(boolean paired) {
        macPaired = paired;
    }

    boolean isMacAuthorized() {
        return macPaired;
    }

    void setNotifForwardingRequested(boolean requested) {
        notifForwardingRequested = requested;
    }

    void loadPairToken(SharedPreferences prefs) {
        String savedToken = prefs.getString(AdbBleService.KEY_PAIR_TOKEN, null);
        if (savedToken != null && savedToken.matches(AdbBleService.PAIR_TOKEN_PATTERN)) {
            storedPairToken = savedToken;
            storedPairTokenBytes = hexToBytes(savedToken);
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
            Log.w(AdbBleService.TAG, "Pair proof staged: no token stored on this Android yet");
            return;
        }
        macPaired = java.security.MessageDigest.isEqual(expected, received);
        Log.i(AdbBleService.TAG, macPaired ? "Mac paired" : "Pair token rejected");
    }

    static byte[] hexToBytes(String hex) {
        if (hex == null || hex.length() % 2 != 0) return null;
        byte[] out = new byte[hex.length() / 2];
        for (int i = 0; i < out.length; i++) {
            int hi = Character.digit(hex.charAt(i * 2), 16);
            int lo = Character.digit(hex.charAt(i * 2 + 1), 16);
            if (hi < 0 || lo < 0) return null;
            out[i] = (byte) ((hi << 4) | lo);
        }
        return out;
    }

    void installConnectionListener() {
        BleClipboardServer ble = clipboard.ble();
        if (ble == null) return;
        ble.setConnectionStateListener(new BleClipboardServer.OnConnectionStateListener() {
            @Override
            public void onConnected(BluetoothDevice device) {
                handleMacConnected(device);
            }

            @Override
            public void onDisconnected(BluetoothDevice device) {
                handleMacDisconnected();
            }
        });
    }

    void handleClipReceived(String text) {
        if (text == null || text.trim().isEmpty()) return;
        clipboard.clearOfflineClip();
        stagedMacHandoverClip = text;
        stagedMacClipNotified = false;
        lastMacClipReceivedAt = System.currentTimeMillis();
        if (clipboard.monitor() != null) {
            clipboard.applyMacClipText(text);
        }
        Log.i(AdbBleService.TAG, "Staged Mac handover clip (" + text.length() + " chars)");
        // A link shared while the Mac is live gets its rich notification right away.
        String trimmed = text.trim();
        if (HandoverNotifications.isLink(trimmed)) {
            stagedMacClipNotified = true;
            handoverExecutor.execute(() -> postHandoverNotification(trimmed));
        }
    }

    void setMacDeviceName(String name) {
        if (name == null) return;
        String trimmed = name.trim();
        if (trimmed.isEmpty()) return;
        if (trimmed.length() > 32) trimmed = trimmed.substring(0, 32);
        if (trimmed.equals(macDeviceName)) return;
        macDeviceName = trimmed;
        Log.i(AdbBleService.TAG, "Mac identified as " + macDeviceName);
        notifications.refreshSilentNotification();
        notifications.requestTileUpdateIfChanged();
    }

    void setScrcpyLive(boolean live) {
        boolean wasLive = isScrcpyLive;
        isScrcpyLive = live;
        if (wasLive && !live) {
            handler.post(this::pausePhoneMedia);
        }
    }

    void pausePhoneMedia() {
        NotificationForwarder nf = NotificationForwarder.getInstance();
        if (nf != null && nf.pauseMedia()) return;
        AudioManager am = (AudioManager) context.getSystemService(Context.AUDIO_SERVICE);
        if (am != null && am.isMusicActive()) {
            am.dispatchMediaKeyEvent(new KeyEvent(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_MEDIA_PAUSE));
            am.dispatchMediaKeyEvent(new KeyEvent(KeyEvent.ACTION_UP, KeyEvent.KEYCODE_MEDIA_PAUSE));
        }
    }

    void applyForwardingGate(boolean listenerConnected) {
        NotificationForwarder nf = NotificationForwarder.getInstance();
        if (nf != null) {
            nf.setForwardingEnabled(notifForwardingRequested && isMacConnected && listenerConnected);
        }
    }

    void handleNotifSubscription(boolean hasSubs) {
        if (!hasSubs) {
            notifForwardingRequested = false;
        }
        applyForwardingGate(true);
        transfer.syncImageServerState();
        if (hasSubs && isMacConnected) {
            UsageTracker usage = telemetry.usageTracker();
            if (usage != null) usage.refreshIfStale();
        }
    }

    void restartPassiveBeaconIfEnabled() {
        BleAdbServer ble = system.bleServer();
        if (ble == null) return;
        BluetoothAdapter bt = BluetoothAdapter.getDefaultAdapter();
        if (bt != null && bt.isEnabled()) {
            ble.startPassiveBeacon();
        }
    }

    void fireStagedHandoverIfFresh() {
        // Mac sleep / disconnected: hand the staged clip over if it is fresh (< 15 min).
        String staged = stagedMacHandoverClip;
        long clipAge = System.currentTimeMillis() - lastMacClipReceivedAt;
        if (staged != null && !stagedMacClipNotified && clipAge < 15 * 60 * 1000) {
            stagedMacClipNotified = true;
            handoverExecutor.execute(() -> postHandoverNotification(staged));
            Log.i(AdbBleService.TAG, "Mac disconnected on sleep -> fired handover notification");
        }
    }

    void handleMacDisconnected() {
        isMacConnected = false;
        macPaired = false;
        pendingPairProof = null;
        endpoint.onLinkDropped();
        setScrcpyLive(false);
        if (system.macMediaNotifier() != null) system.macMediaNotifier().cancel();
        if (system.handoverNotifications() != null) system.handoverNotifications().cancelStream();
        notifForwardingRequested = false;
        // Crash guard: a dropped Mac never leaves a file port open.
        FsServer fs = transfer.fsServer();
        if (fs != null) fs.stop();
        clipboard.clearOfflineGuard();
        if (telemetry.monitor() != null) {
            telemetry.monitor().stop();
        }
        if (clipboard.monitor() != null) {
            clipboard.setMacConnected(false);
        }
        if (transfer.l2capServer() != null) {
            transfer.l2capServer().stop();
        }
        transfer.syncImageServerState();
        restartPassiveBeaconIfEnabled();
        fireStagedHandoverIfFresh();
        notifications.refreshSilentNotification();
        notifications.requestTileUpdateIfChanged();
    }

    void handleMacConnected(BluetoothDevice device) {
        isMacConnected = true;
        macPaired = false;
        pendingPairProof = null;
        String deviceName = null;
        try {
            deviceName = Build.VERSION.SDK_INT >= Build.VERSION_CODES.R
                    ? device.getAlias() : device.getName();
        } catch (SecurityException ignored) {
        }
        if (deviceName != null && !deviceName.trim().isEmpty()) {
            setMacDeviceName(deviceName);
        }
        stagedMacHandoverClip = null;
        BleAdbServer ble = system.bleServer();
        if (ble != null) {
            // GATT link is active: stop 0xADB0 beacon advertising to save BLE radio power.
            ble.stopAdvertising();
        }
        if (telemetry.monitor() != null) {
            telemetry.monitor().start();
        }
        if (clipboard.monitor() != null) {
            clipboard.setMacConnected(true);
        }
        clipboard.rehookClipboardMonitorIfNeeded();
        transfer.syncImageServerState();
        endpoint.refreshEndpointAsync(true);
        // Mac awake & connected: clear any pending handover banners.
        if (system.handoverNotifications() != null) {
            system.handoverNotifications().cancel();
        }
        Log.i(AdbBleService.TAG, "Mac connected, cleared handover notification");
        notifications.refreshSilentNotification();
        notifications.requestTileUpdateIfChanged();
    }

    void postHandoverNotification(String body) {
        HandoverNotifications handover = system.handoverNotifications();
        if (handover != null) {
            handover.postText(body, macDeviceName);
        }
    }

    void resetLinkOnBluetoothOff() {
        isMacConnected = false;
        macPaired = false;
        pendingPairProof = null;
        endpoint.onLinkDropped();
        setScrcpyLive(false);
        notifForwardingRequested = false;
        NotificationForwarder nf = NotificationForwarder.getInstance();
        if (nf != null) {
            nf.setForwardingEnabled(false);
        }
    }

    void sendNotifFrame(byte opcode, Map<String, Object> body) {
        byte[] frame = CborCodec.encodeFrame(opcode, body);
        handoverExecutor.execute(() -> {
            BleClipboardServer ble = clipboard.ble();
            if (ble == null || !isMacConnected) return;
            ble.sendNotifFrame(frame);
        });
    }

    void sendFrameToMac(byte[] frame) {
        BleClipboardServer ble = clipboard.ble();
        if (ble != null) {
            ble.sendNotifFrame(frame);
        }
    }

    void sendMacMediaCommand(String cmd) {
        if (cmd == null) return;
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("cmd", cmd);
        sendNotifFrame(AdbBleService.MSG_MAC_MEDIA_CMD, m);
    }

    void sendStreamOpened() {
        sendNotifFrame(AdbBleService.MSG_STREAM_OPENED, new LinkedHashMap<>());
    }

    void sendStreamDismissed() {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("dismissed", true);
        sendNotifFrame(AdbBleService.MSG_STREAM_OPENED, m);
    }
}
