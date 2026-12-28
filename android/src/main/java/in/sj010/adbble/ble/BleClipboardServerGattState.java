package in.sj010.adbble.ble;

import in.sj010.adbble.adb.AdbWifi;
import in.sj010.adbble.clipboard.ClipItem;
import in.sj010.adbble.clipboard.ClipboardHistory;
import in.sj010.adbble.transfer.HttpAuth;

import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothDevice;
import android.bluetooth.BluetoothGatt;
import android.bluetooth.BluetoothGattCharacteristic;
import android.bluetooth.BluetoothGattDescriptor;
import android.bluetooth.BluetoothGattServer;
import android.bluetooth.BluetoothGattServerCallback;
import android.bluetooth.BluetoothStatusCodes;
import android.bluetooth.BluetoothGattService;
import android.bluetooth.BluetoothManager;
import android.bluetooth.BluetoothProfile;
import android.content.Context;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;

import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.Executor;
import java.util.function.BooleanSupplier;

/**
 * Hosts a BLE GATT server for Clipboard synchronization.
 * Service UUID: ADBB0000-CB00-4400-8000-ADB0CB000001
 * Char Latest:  ADBB0000-CB01-4400-8000-ADB0CB000001 (Read, Notify)
 * Char History: ADBB0000-CB02-4400-8000-ADB0CB000001 (Read)
 * Char Write:   ADBB0000-CB03-4400-8000-ADB0CB000001 (Write)
 */
abstract class BleClipboardServerGattState    {
    static final String TAG = "BleClipboardServer";
    public static final UUID SERVICE_UUID = UUID.fromString("adbb0000-cb00-4400-8000-adb0cb000001");
    public static final UUID CHAR_LATEST_UUID = UUID.fromString("adbb0000-cb01-4400-8000-adb0cb000001");
    public static final UUID CHAR_HISTORY_UUID = UUID.fromString("adbb0000-cb02-4400-8000-adb0cb000001");
    public static final UUID CHAR_WRITE_UUID = UUID.fromString("adbb0000-cb03-4400-8000-adb0cb000001");
    public static final UUID CHAR_CONTROL_UUID = UUID.fromString("adbb0000-cb04-4400-8000-adb0cb000001");
    public static final UUID CHAR_IMAGE_UUID = UUID.fromString("adbb0000-cb05-4400-8000-adb0cb000001");
    public static final UUID CHAR_NOTIF_UUID = UUID.fromString("adbb0000-cb06-4400-8000-adb0cb000001");
    public static final UUID CHAR_TELEMETRY_UUID = UUID.fromString("adbb0000-cb07-4400-8000-adb0cb000001");
    public static final UUID CLIENT_CONFIG_DESC_UUID = UUID.fromString("00002902-0000-1000-8000-00805F9B34FB");
    OnClipReceivedListener clipReceivedListener;
    OnAdbCommandListener adbCommandListener;
    OnFreshClipRequest freshClipRequest;
    Runnable freshClipTimeoutListener;
    volatile Executor responseExecutor;
    volatile AuthCheck authCheck;
    TelemetryProvider telemetryProvider;
    OnTelemetrySubscriptionListener telemetrySubscriptionListener;
    OnImageSubscriptionListener imageSubscriptionListener;
    OnClipSubscriptionListener clipSubscriptionListener;
    OnScreenshotSyncToggleListener screenshotSyncToggleListener;
    OnClipboardImageSyncToggleListener clipboardImageSyncToggleListener;
    OnImagePushRequestedListener imagePushRequestedListener;
    OnConnectionStateListener connectionStateListener;
    OnNotifCommandListener notifCommandListener;
    OnNotifSubscriptionListener notifSubscriptionListener;
    NotifConfigProvider notifConfigProvider;
    BooleanSupplier l2capReadySupplier;
    static final int MAX_GATT_READ_BYTES = 512;
    /** 1-byte CB01 marker telling the Mac to fetch full text from L2CAP `/clip/latest`. */
    static final byte[] CLIP_OVERFLOW_MARKER = new byte[]{0x00}
;
    Context context;
    ClipboardHistory history;
    BluetoothManager bluetoothManager;
    final Handler handler = new Handler(Looper.getMainLooper());
    int startRetryCount = 0;
    volatile BluetoothGattServer gattServer;
    volatile BluetoothGattCharacteristic charLatest;
    volatile BluetoothGattCharacteristic charHistory;
    volatile BluetoothGattCharacteristic charControl;
    volatile BluetoothGattCharacteristic charImage;
    volatile BluetoothGattCharacteristic charNotif;
    volatile BluetoothGattCharacteristic charTelemetry;
    volatile byte lastAdbStatus = AdbWifi.STATUS_NO_SHIZUKU_APP;
    volatile int lastAdbPort = 0;
    volatile String lastAdbIp = "0.0.0.0";
    volatile byte[] lastImagePayload = null;
    int notifChunkSeq = 0;
    final Set<BluetoothDevice> subscribedClipDevices = new HashSet<>();
    final Set<BluetoothDevice> subscribedControlDevices = new HashSet<>();
    final Set<BluetoothDevice> subscribedImageDevices = new HashSet<>();
    final Set<BluetoothDevice> subscribedNotifDevices = new HashSet<>();
    final Set<BluetoothDevice> subscribedTelemetryDevices = new HashSet<>();
    final Map<BluetoothDevice, Integer> deviceMtus = new HashMap<>();
    int telemetryChunkSeq = 0;
    /**
     * The Mac pings CB04 every 12 s. When the Mac app dies without a disconnect,
     * macOS can keep the LE link alive; the Android then keeps advertising off and
     * the next Mac launch can never find it. Silence means the link is dead.
     */
    static final long MAC_SILENCE_TIMEOUT_MS = 60_000;
    volatile long lastMacContact = 0;
    volatile BluetoothDevice connectedDevice;
    final Runnable staleLinkWatchdog = this::checkStaleLink;
    /** Long (prepared) writes still being assembled, per device. */
    final Map<BluetoothDevice, ByteArrayOutputStream> preparedBuffers = new HashMap<>();
    final Map<BluetoothDevice, UUID> preparedCharUuids = new HashMap<>();
    private final Object preparedLock = new Object();
    void clearPrepared() {
        synchronized (preparedLock) {
            preparedBuffers.clear();
            preparedCharUuids.clear();
        }
    }
    /** Parked CB01 reads waiting on a focus-based clipboard read. */
    static final long FRESH_CLIP_TIMEOUT_MS = 2500L;
    final List<PendingClipRead> pendingClipReads = new ArrayList<>();
    final Runnable pendingReadTimeout = () -> {
        if (freshClipTimeoutListener != null) {
            freshClipTimeoutListener.run();
        }
        finishPendingReads();
    }
;
;
    /**
     * A Mac clipboard pull is a CB01 read. The callback is dispatched off the
     * BLE binder thread and invokes {@code onCacheRefreshed} once the cache is
     * ready to answer the parked GATT read.
     */
    public interface OnFreshClipRequest {
        void onFreshClipRequested(Runnable onCacheRefreshed);
    }
    public interface OnAdbCommandListener {
        void onAdbCommand(byte[] payload);
    }
    boolean isAuthorized() {
        return authCheck != null && authCheck.isAuthorized();
    }
    public interface AuthCheck {
        boolean isAuthorized();
    }
    public interface TelemetryProvider {
        byte[] getTelemetryCbor();
    }
    public interface OnTelemetrySubscriptionListener {
        void onTelemetrySubscribed(BluetoothDevice device);
    }
    public interface OnImageSubscriptionListener {
        void onImageSubscribed(BluetoothDevice device);
    }
    public interface OnClipSubscriptionListener {
        void onClipSubscribed(BluetoothDevice device);
    }
    public interface OnScreenshotSyncToggleListener {
        void onScreenshotSyncToggled(boolean enabled);
    }
    public interface OnClipboardImageSyncToggleListener {
        void onClipboardImageSyncToggled(boolean enabled);
    }
    public interface OnImagePushRequestedListener {
        void onImagePushRequested(BluetoothDevice device);
    }
    public interface OnNotifCommandListener {
        void onNotifCommand(BluetoothDevice device, byte opcode, byte[] cborBody);
    }
    public interface OnNotifSubscriptionListener {
        void onNotifSubscriptionChanged(boolean hasSubscribers);
    }
    public interface NotifConfigProvider {
        byte[] getNotifConfigCbor();
    }
    boolean isL2capReady() {
        return l2capReadySupplier != null && l2capReadySupplier.getAsBoolean();
    }
    public interface OnClipReceivedListener {
        void onClipReceived(String text);
    }
    public interface OnConnectionStateListener {
        void onConnected(BluetoothDevice device);
        void onDisconnected(BluetoothDevice device);
    }
    /**
     * Slice of the cached top clip for a CB01 read, or null on a bad offset.
     * Large clips collapse to the 1-byte marker when L2CAP can serve the rest.
     */
    byte[] clipReadSlice(int offset) {
        byte[] fullData = history.getLatestEnvelope();
        if (offset == 0 && fullData.length > MAX_GATT_READ_BYTES && isL2capReady()) {
            fullData = CLIP_OVERFLOW_MARKER;
        }
        if (offset > fullData.length) return null;
        return Arrays.copyOfRange(fullData, offset, fullData.length);
    }
    void dispatchOffUiThread(Runnable work) {
        Executor exec = responseExecutor;
        if (exec != null) {
            try {
                exec.execute(work);
                return;
            } catch (Throwable t) {
                Log.w(TAG, "Response executor rejected work", t);
            }
        }
        if (Looper.myLooper() == Looper.getMainLooper()) {
            work.run();
        } else {
            handler.post(work);
        }
    }
    static final class PendingClipRead {
        final BluetoothDevice device;
        final int requestId;
        final int offset;

        PendingClipRead(BluetoothDevice device, int requestId, int offset) {
            this.device = device;
            this.requestId = requestId;
            this.offset = offset;
        }
    }
    void answerPendingReads(List<PendingClipRead> batch) {
        BluetoothGattServer server = gattServer;
        if (server == null) return;
        for (PendingClipRead read : batch) {
            if (read.device == null || read.requestId < 0) continue;
            byte[] payload = clipReadSlice(read.offset);
            if (payload == null) {
                server.sendResponse(read.device, read.requestId, BluetoothGatt.GATT_INVALID_OFFSET, read.offset, null);
            } else {
                server.sendResponse(read.device, read.requestId, BluetoothGatt.GATT_SUCCESS, read.offset, payload);
            }
        }
    }
    /** Answers parked CB01 reads from the (now fresh) cached top off the UI thread. */
    void finishPendingReads() {
        List<PendingClipRead> batch;
        synchronized (this) {
            handler.removeCallbacks(pendingReadTimeout);
            if (pendingClipReads.isEmpty()) return;
            batch = new ArrayList<>(pendingClipReads);
            pendingClipReads.clear();
        }
        dispatchOffUiThread(() -> answerPendingReads(batch));
    }
    void checkStaleLink() {
        BluetoothDevice device = connectedDevice;
        BluetoothGattServer server = gattServer;
        if (device == null || server == null) return;
        long silence = System.currentTimeMillis() - lastMacContact;
        if (silence < MAC_SILENCE_TIMEOUT_MS) {
            handler.postDelayed(staleLinkWatchdog, Math.max(5_000, MAC_SILENCE_TIMEOUT_MS - silence));
            return;
        }
        Log.w(TAG, "Mac link silent for " + silence + "ms, dropping " + device.getAddress());
        try {
            server.cancelConnection(device);
        } catch (Exception e) {
            Log.w(TAG, "cancelConnection failed", e);
        }
    }
    /** Appends one MTU-sized chunk of a prepared (long) write. */
    void appendPrepared(BluetoothDevice device, UUID charUuid, byte[] value) {
        if (device == null || value == null || value.length == 0) return;
        synchronized (preparedLock) {
            ByteArrayOutputStream baos = preparedBuffers.get(device);
            if (baos == null) {
                baos = new ByteArrayOutputStream();
                preparedBuffers.put(device, baos);
            }
            if (charUuid != null) {
                preparedCharUuids.put(device, charUuid);
            }
            baos.write(value, 0, value.length);
        }
    }
    /** Removes and returns the assembled payload, or null when empty or aborted. */
    byte[] takePrepared(BluetoothDevice device, boolean execute, UUID[] outUuid) {
        if (device == null) return null;
        synchronized (preparedLock) {
            ByteArrayOutputStream baos = preparedBuffers.remove(device);
            UUID u = preparedCharUuids.remove(device);
            if (outUuid != null && outUuid.length > 0) outUuid[0] = u;
            return execute && baos != null && baos.size() > 0 ? baos.toByteArray() : null;
        }
    }
    void dropPrepared(BluetoothDevice device) {
        synchronized (preparedLock) {
            preparedBuffers.remove(device);
            preparedCharUuids.remove(device);
        }
    }
    static final class SubscriptionChange {
        boolean hasNotifSubsNow;
        boolean notifyNotifSub;
        boolean notifyImageSub;
        boolean notifyClipSub;
        boolean notifyTelemetrySub;
    }
}
