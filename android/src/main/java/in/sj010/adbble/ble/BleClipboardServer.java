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
public class BleClipboardServer {
    private static final String TAG = "BleClipboardServer";

    public static final UUID SERVICE_UUID = UUID.fromString("adbb0000-cb00-4400-8000-adb0cb000001");
    public static final UUID CHAR_LATEST_UUID = UUID.fromString("adbb0000-cb01-4400-8000-adb0cb000001");
    public static final UUID CHAR_HISTORY_UUID = UUID.fromString("adbb0000-cb02-4400-8000-adb0cb000001");
    public static final UUID CHAR_WRITE_UUID = UUID.fromString("adbb0000-cb03-4400-8000-adb0cb000001");
    public static final UUID CHAR_CONTROL_UUID = UUID.fromString("adbb0000-cb04-4400-8000-adb0cb000001");
    public static final UUID CHAR_IMAGE_UUID = UUID.fromString("adbb0000-cb05-4400-8000-adb0cb000001");
    public static final UUID CHAR_NOTIF_UUID = UUID.fromString("adbb0000-cb06-4400-8000-adb0cb000001");
    public static final UUID CHAR_TELEMETRY_UUID = UUID.fromString("adbb0000-cb07-4400-8000-adb0cb000001");
    public static final UUID CLIENT_CONFIG_DESC_UUID = UUID.fromString("00002902-0000-1000-8000-00805F9B34FB");

    public interface OnClipReceivedListener {
        void onClipReceived(String text);
    }
    private OnClipReceivedListener clipReceivedListener;

    public interface OnAdbCommandListener {
        void onAdbCommand(byte[] payload);
    }
    private OnAdbCommandListener adbCommandListener;

    /**
     * A Mac clipboard pull is a CB01 read. The callback is dispatched off the
     * BLE binder thread and invokes {@code onCacheRefreshed} once the cache is
     * ready to answer the parked GATT read.
     */
    public interface OnFreshClipRequest {
        void onFreshClipRequested(Runnable onCacheRefreshed);
    }
    private OnFreshClipRequest freshClipRequest;
    private Runnable freshClipTimeoutListener;
    private volatile Executor responseExecutor;

    public void setFreshClipRequestListener(OnFreshClipRequest listener) {
        this.freshClipRequest = listener;
    }

    public void setFreshClipTimeoutListener(Runnable listener) {
        this.freshClipTimeoutListener = listener;
    }

    public void setResponseExecutor(Executor executor) {
        this.responseExecutor = executor;
    }

    public void setAdbCommandListener(OnAdbCommandListener listener) {
        this.adbCommandListener = listener;
    }

    public interface AuthCheck {
        boolean isAuthorized();
    }
    private volatile AuthCheck authCheck;

    public void setAuthCheck(AuthCheck check) {
        this.authCheck = check;
    }

    private boolean isAuthorized() {
        return authCheck != null && authCheck.isAuthorized();
    }

    public interface TelemetryProvider {
        byte[] getTelemetryCbor();
    }
    private TelemetryProvider telemetryProvider;

    public void setTelemetryProvider(TelemetryProvider provider) {
        this.telemetryProvider = provider;
    }

    public interface OnTelemetrySubscriptionListener {
        void onTelemetrySubscribed(BluetoothDevice device);
    }
    private OnTelemetrySubscriptionListener telemetrySubscriptionListener;

    public void setTelemetrySubscriptionListener(OnTelemetrySubscriptionListener listener) {
        this.telemetrySubscriptionListener = listener;
    }

    public interface OnImagePushRequestedListener {
        void onImagePushRequested(BluetoothDevice device);
    }

    public interface OnImageSubscriptionListener {
        void onImageSubscribed(BluetoothDevice device);
    }
    private OnImageSubscriptionListener imageSubscriptionListener;

    public void setImageSubscriptionListener(OnImageSubscriptionListener listener) {
        this.imageSubscriptionListener = listener;
    }

    public interface OnClipSubscriptionListener {
        void onClipSubscribed(BluetoothDevice device);
    }
    private OnClipSubscriptionListener clipSubscriptionListener;

    public void setClipSubscriptionListener(OnClipSubscriptionListener listener) {
        this.clipSubscriptionListener = listener;
    }

    public interface OnScreenshotSyncToggleListener {
        void onScreenshotSyncToggled(boolean enabled);
    }
    private OnScreenshotSyncToggleListener screenshotSyncToggleListener;

    public void setScreenshotSyncToggleListener(OnScreenshotSyncToggleListener listener) {
        this.screenshotSyncToggleListener = listener;
    }

    public interface OnClipboardImageSyncToggleListener {
        void onClipboardImageSyncToggled(boolean enabled);
    }
    private OnClipboardImageSyncToggleListener clipboardImageSyncToggleListener;

    public void setClipboardImageSyncToggleListener(OnClipboardImageSyncToggleListener listener) {
        this.clipboardImageSyncToggleListener = listener;
    }
    private OnImagePushRequestedListener imagePushRequestedListener;

    public void setImagePushRequestedListener(OnImagePushRequestedListener listener) {
        this.imagePushRequestedListener = listener;
    }

    public interface OnConnectionStateListener {
        void onConnected(BluetoothDevice device);
        void onDisconnected(BluetoothDevice device);
    }
    private OnConnectionStateListener connectionStateListener;

    public interface OnNotifCommandListener {
        void onNotifCommand(BluetoothDevice device, byte opcode, byte[] cborBody);
    }
    private OnNotifCommandListener notifCommandListener;

    public interface OnNotifSubscriptionListener {
        void onNotifSubscriptionChanged(boolean hasSubscribers);
    }
    private OnNotifSubscriptionListener notifSubscriptionListener;

    public interface NotifConfigProvider {
        byte[] getNotifConfigCbor();
    }
    private NotifConfigProvider notifConfigProvider;

    public void setNotifCommandListener(OnNotifCommandListener listener) {
        this.notifCommandListener = listener;
    }

    public void setNotifSubscriptionListener(OnNotifSubscriptionListener listener) {
        this.notifSubscriptionListener = listener;
    }

    public void setNotifConfigProvider(NotifConfigProvider provider) {
        this.notifConfigProvider = provider;
    }

    private BooleanSupplier l2capReadySupplier;

    public void setL2capReadySupplier(BooleanSupplier supplier) {
        this.l2capReadySupplier = supplier;
    }

    private boolean isL2capReady() {
        return l2capReadySupplier != null && l2capReadySupplier.getAsBoolean();
    }

    private static final int MAX_GATT_READ_BYTES = 512;
    /** 1-byte CB01 marker telling the Mac to fetch full text from L2CAP `/clip/latest`. */
    private static final byte[] CLIP_OVERFLOW_MARKER = new byte[]{0x00};

    private final Context context;
    private final ClipboardHistory history;
    private final BluetoothManager bluetoothManager;
    private final Handler handler = new Handler(Looper.getMainLooper());
    private int startRetryCount = 0;
    private BluetoothGattServer gattServer;
    private BluetoothGattCharacteristic charLatest;
    private BluetoothGattCharacteristic charHistory;
    private BluetoothGattCharacteristic charControl;
    private BluetoothGattCharacteristic charImage;
    private BluetoothGattCharacteristic charNotif;
    private BluetoothGattCharacteristic charTelemetry;
    private volatile byte lastAdbStatus = AdbWifi.STATUS_NO_SHIZUKU_APP;
    private volatile int lastAdbPort = 0;
    private volatile String lastAdbIp = "0.0.0.0";
    private volatile byte[] lastImagePayload = null;
    private int notifChunkSeq = 0;

    private final Set<BluetoothDevice> subscribedClipDevices = new HashSet<>();
    private final Set<BluetoothDevice> subscribedControlDevices = new HashSet<>();
    private final Set<BluetoothDevice> subscribedImageDevices = new HashSet<>();
    private final Set<BluetoothDevice> subscribedNotifDevices = new HashSet<>();
    private final Set<BluetoothDevice> subscribedTelemetryDevices = new HashSet<>();
    private final Map<BluetoothDevice, Integer> deviceMtus = new HashMap<>();
    private int telemetryChunkSeq = 0;
    /**
     * The Mac pings CB04 every 12 s. When the Mac app dies without a disconnect,
     * macOS can keep the LE link alive; the Android then keeps advertising off and
     * the next Mac launch can never find it. Silence means the link is dead.
     */
    private static final long MAC_SILENCE_TIMEOUT_MS = 60_000;
    private volatile long lastMacContact = 0;
    private volatile BluetoothDevice connectedDevice;
    private final Runnable staleLinkWatchdog = this::checkStaleLink;
    /** Long (prepared) writes still being assembled, per device. */
    private final Map<BluetoothDevice, ByteArrayOutputStream> preparedBuffers = new HashMap<>();
    private final Map<BluetoothDevice, UUID> preparedCharUuids = new HashMap<>();
    private final Object preparedLock = new Object();
    /** Parked CB01 reads waiting on a focus-based clipboard read. */
    private static final long FRESH_CLIP_TIMEOUT_MS = 2500L;
    private static final class PendingClipRead {
        final BluetoothDevice device;
        final int requestId;
        final int offset;

        PendingClipRead(BluetoothDevice device, int requestId, int offset) {
            this.device = device;
            this.requestId = requestId;
            this.offset = offset;
        }
    }
    private final List<PendingClipRead> pendingClipReads = new ArrayList<>();
    private final Runnable pendingReadTimeout = () -> {
        if (freshClipTimeoutListener != null) {
            freshClipTimeoutListener.run();
        }
        finishPendingReads();
    };

    public BleClipboardServer(Context context, ClipboardHistory history) {
        this.context = context;
        this.history = history;
        this.bluetoothManager = (BluetoothManager) context.getSystemService(Context.BLUETOOTH_SERVICE);
    }

    private BluetoothGattService buildService() {
            BluetoothGattService service = new BluetoothGattService(SERVICE_UUID, BluetoothGattService.SERVICE_TYPE_PRIMARY);

            // 1. Latest Clip (Read + Notify)
            charLatest = new BluetoothGattCharacteristic(
                    CHAR_LATEST_UUID,
                    BluetoothGattCharacteristic.PROPERTY_READ | BluetoothGattCharacteristic.PROPERTY_NOTIFY,
                    BluetoothGattCharacteristic.PERMISSION_READ
            );
            BluetoothGattDescriptor cccd = cccd();
            charLatest.addDescriptor(cccd);
            service.addCharacteristic(charLatest);

            // 2. History Dump (Read)
            charHistory = new BluetoothGattCharacteristic(
                    CHAR_HISTORY_UUID,
                    BluetoothGattCharacteristic.PROPERTY_READ,
                    BluetoothGattCharacteristic.PERMISSION_READ
            );
            service.addCharacteristic(charHistory);

            // 3. Write Clip from Mac (Write)
            BluetoothGattCharacteristic charWrite = new BluetoothGattCharacteristic(
                    CHAR_WRITE_UUID,
                    BluetoothGattCharacteristic.PROPERTY_WRITE | BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE,
                    BluetoothGattCharacteristic.PERMISSION_WRITE
            );
            service.addCharacteristic(charWrite);

            // 4. ADB Control (Write, Notify, Read)
            charControl = new BluetoothGattCharacteristic(
                    CHAR_CONTROL_UUID,
                    BluetoothGattCharacteristic.PROPERTY_READ | BluetoothGattCharacteristic.PROPERTY_WRITE
                            | BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE | BluetoothGattCharacteristic.PROPERTY_NOTIFY,
                    BluetoothGattCharacteristic.PERMISSION_READ | BluetoothGattCharacteristic.PERMISSION_WRITE
            );
            BluetoothGattDescriptor controlCccd = cccd();
            charControl.addDescriptor(controlCccd);
            service.addCharacteristic(charControl);

            // 5. Image Sync Notification & Trigger (CB05)
            charImage = new BluetoothGattCharacteristic(
                    CHAR_IMAGE_UUID,
                    BluetoothGattCharacteristic.PROPERTY_READ | BluetoothGattCharacteristic.PROPERTY_WRITE
                            | BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE | BluetoothGattCharacteristic.PROPERTY_NOTIFY,
                    BluetoothGattCharacteristic.PERMISSION_READ | BluetoothGattCharacteristic.PERMISSION_WRITE
            );
            BluetoothGattDescriptor imageCccd = cccd();
            charImage.addDescriptor(imageCccd);
            service.addCharacteristic(charImage);

            // 6. Notification Forwarding & Media/Call Control (CB06)
            charNotif = new BluetoothGattCharacteristic(
                    CHAR_NOTIF_UUID,
                    BluetoothGattCharacteristic.PROPERTY_READ | BluetoothGattCharacteristic.PROPERTY_WRITE
                            | BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE | BluetoothGattCharacteristic.PROPERTY_NOTIFY,
                    BluetoothGattCharacteristic.PERMISSION_READ | BluetoothGattCharacteristic.PERMISSION_WRITE
            );
            BluetoothGattDescriptor notifCccd = cccd();
            charNotif.addDescriptor(notifCccd);
            service.addCharacteristic(charNotif);

            // 7. Device Telemetry (CB07: Read + Notify)
            charTelemetry = new BluetoothGattCharacteristic(
                    CHAR_TELEMETRY_UUID,
                    BluetoothGattCharacteristic.PROPERTY_READ | BluetoothGattCharacteristic.PROPERTY_NOTIFY,
                    BluetoothGattCharacteristic.PERMISSION_READ
            );
            BluetoothGattDescriptor telemetryCccd = cccd();
            charTelemetry.addDescriptor(telemetryCccd);
            service.addCharacteristic(charTelemetry);

        return service;
    }

    private static BluetoothGattDescriptor cccd() {
        return new BluetoothGattDescriptor(
                CLIENT_CONFIG_DESC_UUID,
                BluetoothGattDescriptor.PERMISSION_READ | BluetoothGattDescriptor.PERMISSION_WRITE
        );
    }

    public synchronized void start() {
        if (bluetoothManager == null) return;

        BluetoothAdapter adapter = bluetoothManager.getAdapter();
        if (adapter == null || !adapter.isEnabled()) {
            Log.w(TAG, "Bluetooth not ready, cannot start GATT server");
            return;
        }

        // Clean up any stale or orphaned GATT server before creating new one
        closeServer();

        try {
            gattServer = bluetoothManager.openGattServer(context, gattServerCallback);
            if (gattServer == null) {
                Log.e(TAG, "Failed to open GATT server");
                if (startRetryCount < 3 && adapter.isEnabled()) {
                    startRetryCount++;
                    Log.i(TAG, "Scheduling GATT server retry #" + startRetryCount);
                    handler.postDelayed(this::start, 1000);
                }
                return;
            }
            startRetryCount = 0;

            gattServer.addService(buildService());
            Log.i(TAG, "BLE Clipboard GATT server active with CB00 service");
        } catch (Throwable t) {
            Log.e(TAG, "Error starting GATT server", t);
        }
    }

    public void setClipReceivedListener(OnClipReceivedListener listener) {
        this.clipReceivedListener = listener;
    }

    public void setConnectionStateListener(OnConnectionStateListener listener) {
        this.connectionStateListener = listener;
    }

    /** Appends one MTU-sized chunk of a prepared (long) write. */
    private void appendPrepared(BluetoothDevice device, UUID charUuid, byte[] value) {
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
    private byte[] takePrepared(BluetoothDevice device, boolean execute, UUID[] outUuid) {
        if (device == null) return null;
        synchronized (preparedLock) {
            ByteArrayOutputStream baos = preparedBuffers.remove(device);
            UUID u = preparedCharUuids.remove(device);
            if (outUuid != null && outUuid.length > 0) outUuid[0] = u;
            return execute && baos != null && baos.size() > 0 ? baos.toByteArray() : null;
        }
    }

    private void dropPrepared(BluetoothDevice device) {
        synchronized (preparedLock) {
            preparedBuffers.remove(device);
            preparedCharUuids.remove(device);
        }
    }

    /**
     * Slice of the cached top clip for a CB01 read, or null on a bad offset.
     * Large clips collapse to the 1-byte marker when L2CAP can serve the rest.
     */
    private byte[] clipReadSlice(int offset) {
        byte[] fullData = history.getLatestEnvelope();
        if (offset == 0 && fullData.length > MAX_GATT_READ_BYTES && isL2capReady()) {
            fullData = CLIP_OVERFLOW_MARKER;
        }
        if (offset > fullData.length) return null;
        return Arrays.copyOfRange(fullData, offset, fullData.length);
    }

    /** Answers parked CB01 reads from the (now fresh) cached top off the UI thread. */
    private void finishPendingReads() {
        List<PendingClipRead> batch;
        synchronized (this) {
            handler.removeCallbacks(pendingReadTimeout);
            if (pendingClipReads.isEmpty()) return;
            batch = new ArrayList<>(pendingClipReads);
            pendingClipReads.clear();
        }
        dispatchOffUiThread(() -> answerPendingReads(batch));
    }

    private void dispatchOffUiThread(Runnable work) {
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

    private void answerPendingReads(List<PendingClipRead> batch) {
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

    private boolean parkClipReadIfNeeded(BluetoothDevice device, int requestId, int offset) {
        OnFreshClipRequest listener = freshClipRequest;
        if (listener == null) return false;
        PendingClipRead entry = new PendingClipRead(device, requestId, offset);
        boolean needLaunch;
        synchronized (this) {
            needLaunch = pendingClipReads.isEmpty();
            pendingClipReads.add(entry);
        }
        if (needLaunch) {
            handler.postDelayed(pendingReadTimeout, FRESH_CLIP_TIMEOUT_MS);
            dispatchOffUiThread(() -> listener.onFreshClipRequested(this::finishPendingReads));
        }
        return true;
    }

    private synchronized void dropPendingReads(BluetoothDevice device) {
        if (device == null) {
            pendingClipReads.clear();
        } else {
            pendingClipReads.removeIf(r -> device.equals(r.device));
        }
        if (pendingClipReads.isEmpty()) {
            handler.removeCallbacks(pendingReadTimeout);
        }
    }

    private void dispatchNotifCommand(BluetoothDevice device, byte[] value) {
        if (value == null || value.length == 0 || notifCommandListener == null) return;
        byte opcode = value[0];
        byte[] body = value.length > 1 ? Arrays.copyOfRange(value, 1, value.length) : new byte[0];
        // Off the GATT callback thread: decode + notification IPC must not
        // run inline before sendResponse (Android stays cheap).
        handler.post(() -> notifCommandListener.onNotifCommand(device, opcode, body));
    }

    private void dispatchClipboardPayload(byte[] value) {
        if (value == null || value.length == 0) return;
        String text = new String(value, StandardCharsets.UTF_8);
        if (text.trim().isEmpty()) return;
        Log.i(TAG, "Received clipboard text from Mac (" + text.length() + " chars): " + preview(text));
        if (clipReceivedListener != null) {
            clipReceivedListener.onClipReceived(text);
        }
    }

    private static String preview(String text) {
        return text.length() > 30 ? text.substring(0, 30) + "..." : text;
    }

    public synchronized void stop() {
        startRetryCount = 0;
        handler.removeCallbacksAndMessages(null);
        if (closeServer()) {
            Log.i(TAG, "BLE Clipboard GATT server stopped");
        }
    }

    /** Closes the GATT server and drops all per-device state. Returns true if one was open. */
    private synchronized boolean closeServer() {
        boolean hadServer = gattServer != null;
        if (hadServer) {
            try {
                gattServer.close();
            } catch (Exception ignored) {}
            gattServer = null;
        }
        charLatest = null;
        charHistory = null;
        charControl = null;
        charImage = null;
        charNotif = null;
        charTelemetry = null;
        subscribedClipDevices.clear();
        subscribedControlDevices.clear();
        subscribedImageDevices.clear();
        subscribedNotifDevices.clear();
        subscribedTelemetryDevices.clear();
        deviceMtus.clear();
        synchronized (preparedLock) {
            preparedBuffers.clear();
            preparedCharUuids.clear();
        }
        handler.removeCallbacks(staleLinkWatchdog);
        dropPendingReads(null);
        connectedDevice = null;
        lastMacContact = 0;
        return hadServer;
    }

    private void noteMacContact(BluetoothDevice device) {
        if (device != null) connectedDevice = device;
        lastMacContact = System.currentTimeMillis();
    }

    private void armStaleLinkWatchdog() {
        handler.removeCallbacks(staleLinkWatchdog);
        handler.postDelayed(staleLinkWatchdog, MAC_SILENCE_TIMEOUT_MS);
    }

    private void checkStaleLink() {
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

    public synchronized boolean hasNotifSubscribers() {
        return !subscribedNotifDevices.isEmpty();
    }

    public synchronized boolean hasClipSubscribers() {
        return !subscribedClipDevices.isEmpty();
    }

    public synchronized boolean hasImageSubscribers() {
        return !subscribedImageDevices.isEmpty();
    }

    /**
     * Sends a CB06 notification frame to all subscribed Mac devices, automatically
     * splitting into 4-byte-header chunks when larger than the device's ATT MTU.
     */
    public synchronized void sendNotifFrame(byte[] frame) {
        if (gattServer == null || charNotif == null || subscribedNotifDevices.isEmpty() || frame == null || frame.length == 0) {
            return;
        }
        for (BluetoothDevice device : subscribedNotifDevices) {
            int maxAtt = maxAttPayloadBytes(device);
            if (frame.length <= maxAtt) {
                sendSingleNotifPacket(device, frame);
            } else {
                int chunkDataMax = Math.max(16, maxAtt - 4);
                int total = (frame.length + chunkDataMax - 1) / chunkDataMax;
                if (total > 250) {
                    Log.w(TAG, "CB06 frame too large (" + frame.length + " bytes), dropping");
                    continue;
                }
                int seq = (notifChunkSeq++) & 0xFF;
                for (int idx = 0; idx < total; idx++) {
                    int start = idx * chunkDataMax;
                    int end = Math.min(frame.length, start + chunkDataMax);
                    byte[] pkt = new byte[4 + (end - start)];
                    pkt[0] = (byte) 0x80;
                    pkt[1] = (byte) seq;
                    pkt[2] = (byte) idx;
                    pkt[3] = (byte) total;
                    System.arraycopy(frame, start, pkt, 4, end - start);
                    sendSingleNotifPacket(device, pkt);
                }
            }
        }
    }

    private void sendSingleNotifPacket(BluetoothDevice device, byte[] packet) {
        notifyCharacteristic(device, charNotif, packet);
    }

    /**
     * Single place for the API-33 notify signature split and error handling, so
     * every characteristic notification follows the same path.
     */
    private boolean notifyCharacteristic(BluetoothDevice device, BluetoothGattCharacteristic characteristic,
                                         byte[] payload) {
        if (device == null || characteristic == null || payload == null) return false;
        try {
            characteristic.setValue(payload);
            if (Build.VERSION.SDK_INT >= 33) {
                int status = gattServer.notifyCharacteristicChanged(device, characteristic, false, payload);
                if (status != BluetoothStatusCodes.SUCCESS) {
                    Log.w(TAG, "Notify failed (" + status + ") " + characteristic.getUuid()
                            + " to " + device.getAddress());
                    return false;
                }
                return true;
            }
            if (!gattServer.notifyCharacteristicChanged(device, characteristic, false)) {
                Log.w(TAG, "Notify failed " + characteristic.getUuid() + " to " + device.getAddress());
                return false;
            }
            return true;
        } catch (Exception e) {
            Log.w(TAG, "Failed notify " + characteristic.getUuid() + " to " + device.getAddress(), e);
            return false;
        }
    }

    private void notifySubscribers(Set<BluetoothDevice> targets, BluetoothGattCharacteristic characteristic,
                                   byte[] payload) {
        if (characteristic == null || payload == null) return;
        for (BluetoothDevice device : targets) {
            notifyCharacteristic(device, characteristic, payload);
        }
    }

    public synchronized void notifyTelemetry(byte[] payload) {
        if (gattServer == null || charTelemetry == null || subscribedTelemetryDevices.isEmpty() || payload == null) {
            return;
        }
        for (BluetoothDevice device : subscribedTelemetryDevices) {
            int max = maxAttPayloadBytes(device);
            if (payload.length <= max) {
                notifyCharacteristic(device, charTelemetry, payload);
                continue;
            }
            int chunkSize = Math.max(1, max - 4);
            int total = (payload.length + chunkSize - 1) / chunkSize;
            if (total > 255) {
                Log.w(TAG, "CB07 telemetry too large (" + payload.length + " bytes, " + total + " chunks), dropping");
                continue;
            }
            byte seq = (byte) (telemetryChunkSeq++ & 0xFF);
            for (int i = 0; i < total; i++) {
                int start = i * chunkSize;
                int end = Math.min(payload.length, start + chunkSize);
                byte[] pkt = new byte[4 + (end - start)];
                pkt[0] = (byte) 0x80;
                pkt[1] = seq;
                pkt[2] = (byte) i;
                pkt[3] = (byte) total;
                System.arraycopy(payload, start, pkt, 4, end - start);
                if (!notifyCharacteristic(device, charTelemetry, pkt)) {
                    Log.w(TAG, "CB07 telemetry chunk " + (i + 1) + "/" + total + " rejected; dropping payload");
                    break;
                }
            }
        }
    }

    public synchronized void notifyAdbResult(byte status, int port, String ip) {
        lastAdbStatus = status;
        lastAdbPort = port;
        lastAdbIp = ip != null ? ip : "0.0.0.0";
        if (gattServer == null || charControl == null || subscribedControlDevices.isEmpty()) {
            return;
        }

        byte[] payload = buildAdbControlPayload(status, port, lastAdbIp);
        notifySubscribers(subscribedControlDevices, charControl, payload);
        Log.i(TAG, "Notified ADB state (status=" + status + ", ip=" + lastAdbIp + ", port=" + port + ")");
    }

    private static byte[] buildAdbControlPayload(byte status, int port, String ip) {
        byte[] payload = new byte[7];
        payload[0] = status;
        payload[1] = (byte) ((port >> 8) & 0xFF);
        payload[2] = (byte) (port & 0xFF);
        if (ip != null && !ip.isEmpty() && !"0.0.0.0".equals(ip)) {
            try {
                byte[] addr = java.net.InetAddress.getByName(ip).getAddress();
                if (addr.length == 4) {
                    System.arraycopy(addr, 0, payload, 3, 4);
                }
            } catch (Exception ignored) {}
        }
        return payload;
    }

    /**
     * Storage endpoint reply: [0x08][port 2B BE][IPv4 4B][token UTF-8].
     * Port 0 tells the Mac the Android could not open the file server.
     */
    public synchronized void notifyFsResult(int port, String ip) {
        if (gattServer == null || charControl == null) return;
        byte[] token = HttpAuth.token(context).getBytes(java.nio.charset.StandardCharsets.UTF_8);
        byte[] payload = new byte[7 + token.length];
        payload[0] = 0x08;
        payload[1] = (byte) ((port >> 8) & 0xFF);
        payload[2] = (byte) (port & 0xFF);
        try {
            byte[] addr = java.net.InetAddress.getByName(ip != null ? ip : "0.0.0.0").getAddress();
            if (addr.length == 4) System.arraycopy(addr, 0, payload, 3, 4);
        } catch (Exception ignored) {
        }
        System.arraycopy(token, 0, payload, 7, token.length);
        notifySubscribers(subscribedControlDevices, charControl, payload);
        Log.i(TAG, "Notified storage endpoint (port=" + port + ", ip=" + ip + ")");
    }

    /**
     * ADR-008: `[0x0A][count]` on CB04. Pushed when the slot changes and as a
     * reply to the Mac's 0x0A request, so a reconnect learns about a waiting
     * share without the Android polling anything.
     */
    public synchronized void notifyShareAvailable(int count) {
        if (gattServer == null || charControl == null) return;
        byte[] payload = new byte[]{0x0A, (byte) Math.max(0, Math.min(255, count))};
        notifySubscribers(subscribedControlDevices, charControl, payload);
        Log.i(TAG, "Notified share manifest (count=" + count + ")");
    }

    /**
     * Transfer-layer install result: `[0x0B][0x00]` or `[0x0B][0x01][error]`.
     * Trimmed to one short line so the frame stays inside one ATT notify.
     */
    public synchronized void notifyInstallResult(boolean ok, String message) {
        if (gattServer == null || charControl == null) return;
        byte[] msg = new byte[0];
        if (!ok && message != null && !message.isEmpty()) {
            String cut = message.length() > 200 ? message.substring(0, 200) : message;
            msg = cut.getBytes(java.nio.charset.StandardCharsets.UTF_8);
        }
        byte[] payload = new byte[2 + msg.length];
        payload[0] = 0x0B;
        payload[1] = (byte) (ok ? 0x00 : 0x01);
        System.arraycopy(msg, 0, payload, 2, msg.length);
        notifySubscribers(subscribedControlDevices, charControl, payload);
        Log.i(TAG, "Notified install result (ok=" + ok + ")");
    }

    public synchronized boolean isAlive() {
        return gattServer != null;
    }

    private int maxAttPayloadBytes(BluetoothDevice device) {
        Integer mtu = deviceMtus.get(device);
        return Math.max(20, (mtu != null ? mtu : 185) - 3);
    }

    public synchronized void notifyNewClip(ClipItem item) {
        if (item == null) return;
        if (gattServer == null || charLatest == null || subscribedClipDevices.isEmpty()) {
            return;
        }

        byte[] payload = ClipboardHistory.encodeEnvelope(item.seq, item.lastCopiedAtMs, item.textBody);
        boolean l2capReady = isL2capReady();
        for (BluetoothDevice device : subscribedClipDevices) {
            byte[] wire = (l2capReady && payload.length > maxAttPayloadBytes(device))
                    ? CLIP_OVERFLOW_MARKER
                    : payload;
            notifyCharacteristic(device, charLatest, wire);
        }
    }

    public synchronized void notifyImageAvailable(int port, int size, byte[] sha256Bytes, int psm,
                                                  long seq, long lastCopiedAtMs) {
        // [0x01][port 2B][size 4B][sha256 32B][psm 2B][seq 8B][last_copied_at_ms 8B]
        byte[] payload = new byte[1 + 2 + 4 + 32 + 2 + 8 + 8];
        payload[0] = 0x01;
        payload[1] = (byte) ((port >> 8) & 0xFF);
        payload[2] = (byte) (port & 0xFF);
        payload[3] = (byte) ((size >> 24) & 0xFF);
        payload[4] = (byte) ((size >> 16) & 0xFF);
        payload[5] = (byte) ((size >> 8) & 0xFF);
        payload[6] = (byte) (size & 0xFF);
        if (sha256Bytes != null && sha256Bytes.length == 32) {
            System.arraycopy(sha256Bytes, 0, payload, 7, 32);
        }
        payload[39] = (byte) ((psm >> 8) & 0xFF);
        payload[40] = (byte) (psm & 0xFF);
        for (int i = 0; i < 8; i++) {
            payload[41 + i] = (byte) ((seq >>> (56 - i * 8)) & 0xFF);
            payload[49 + i] = (byte) ((lastCopiedAtMs >>> (56 - i * 8)) & 0xFF);
        }
        lastImagePayload = payload;

        if (gattServer == null || charImage == null || subscribedImageDevices.isEmpty()) {
            return;
        }

        notifySubscribers(subscribedImageDevices, charImage, payload);
        Log.i(TAG, "Notified image available (port=" + port + ", psm=" + psm + ", size=" + size
                + ", seq=" + seq + ")");
    }

    public synchronized void notifyImageServerReady(BluetoothDevice targetDevice, int port, int psm) {
        if (gattServer == null || charImage == null) return;
        // [0x03][port:2B][psm:2B][http token UTF-8] so a fresh Mac can authenticate over HTTP & L2CAP at once.
        byte[] token = HttpAuth.token(context).getBytes(java.nio.charset.StandardCharsets.UTF_8);
        byte[] payload = new byte[5 + token.length];
        payload[0] = 0x03; // Action: Server Ready
        payload[1] = (byte) ((port >> 8) & 0xFF);
        payload[2] = (byte) (port & 0xFF);
        payload[3] = (byte) ((psm >> 8) & 0xFF);
        payload[4] = (byte) (psm & 0xFF);
        System.arraycopy(token, 0, payload, 5, token.length);
        Set<BluetoothDevice> targets = targetDevice != null
                ? java.util.Collections.singleton(targetDevice)
                : subscribedImageDevices;
        notifySubscribers(targets, charImage, payload);
        Log.i(TAG, "Notified image server ready (port=" + port + ", psm=" + psm + ")");
    }

    private final BluetoothGattServerCallback gattServerCallback = new BluetoothGattServerCallback() {
        @Override
        public void onConnectionStateChange(BluetoothDevice device, int status, int newState) {
            Log.i(TAG, "onConnectionStateChange: device=" + (device != null ? device.getAddress() : "null")
                    + " status=" + status + " newState=" + newState);
            if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                if (device != null && device.equals(connectedDevice)) connectedDevice = null;
                handler.removeCallbacks(staleLinkWatchdog);
                dropPendingReads(device);
                boolean notifSubChanged = false;
                synchronized (BleClipboardServer.this) {
                    subscribedClipDevices.remove(device);
                    subscribedControlDevices.remove(device);
                    subscribedImageDevices.remove(device);
                    subscribedTelemetryDevices.remove(device);
                    if (subscribedNotifDevices.remove(device)) {
                        notifSubChanged = subscribedNotifDevices.isEmpty();
                    }
                    deviceMtus.remove(device);
                }
                if (notifSubChanged && notifSubscriptionListener != null) {
                    notifSubscriptionListener.onNotifSubscriptionChanged(false);
                }
                dropPrepared(device);
                Log.i(TAG, "Device disconnected: " + (device != null ? device.getAddress() : "null"));
                if (connectionStateListener != null) {
                    connectionStateListener.onDisconnected(device);
                }
            } else if (newState == BluetoothProfile.STATE_CONNECTED) {
                noteMacContact(device);
                armStaleLinkWatchdog();
                Log.i(TAG, "Device connected: " + (device != null ? device.getAddress() : "null"));
                if (connectionStateListener != null) {
                    connectionStateListener.onConnected(device);
                }
            }
        }

        @Override
        public void onCharacteristicReadRequest(BluetoothDevice device, int requestId, int offset, BluetoothGattCharacteristic characteristic) {
            noteMacContact(device);
            if (!isAuthorized()) {
                gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_INSUFFICIENT_AUTHENTICATION, offset, null);
                return;
            }
            UUID uuid = characteristic.getUuid();
            byte[] fullData = new byte[0];

            if (CHAR_LATEST_UUID.equals(uuid)) {
                if (offset == 0 && parkClipReadIfNeeded(device, requestId, offset)) {
                    return;
                }
                byte[] slice = clipReadSlice(offset);
                if (slice == null) {
                    gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_INVALID_OFFSET, offset, null);
                } else {
                    gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, slice);
                }
                return;
            } else if (CHAR_HISTORY_UUID.equals(uuid)) {
                fullData = history.getPageCbor(0L, 0L, 0, Long.MAX_VALUE, Long.MAX_VALUE);
            } else if (CHAR_CONTROL_UUID.equals(uuid)) {
                fullData = buildAdbControlPayload(lastAdbStatus, lastAdbPort, lastAdbIp);
            } else if (CHAR_IMAGE_UUID.equals(uuid)) {
                fullData = lastImagePayload != null ? lastImagePayload : new byte[]{0x00};
            } else if (CHAR_NOTIF_UUID.equals(uuid)) {
                fullData = notifConfigProvider != null ? notifConfigProvider.getNotifConfigCbor() : new byte[0];
            } else if (CHAR_TELEMETRY_UUID.equals(uuid)) {
                fullData = telemetryProvider != null ? telemetryProvider.getTelemetryCbor() : new byte[0];
            }

            if (offset > fullData.length) {
                gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_INVALID_OFFSET, offset, null);
                return;
            }

            byte[] slice = Arrays.copyOfRange(fullData, offset, fullData.length);
            gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, slice);
        }

        @Override
        public void onCharacteristicWriteRequest(BluetoothDevice device, int requestId, BluetoothGattCharacteristic characteristic, boolean preparedWrite, boolean responseNeeded, int offset, byte[] value) {
            noteMacContact(device);
            UUID uuid = characteristic.getUuid();
            boolean isPreAuthControl = CHAR_CONTROL_UUID.equals(uuid)
                    && value != null && value.length > 0
                    && (value[0] == 0x06 || value[0] == 0x07);
            if (!isPreAuthControl && !isAuthorized()) {
                if (responseNeeded) {
                    gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_INSUFFICIENT_AUTHENTICATION, offset, null);
                }
                return;
            }
            Log.i(TAG, "onCharacteristicWriteRequest called: uuid=" + uuid + " preparedWrite=" + preparedWrite + " responseNeeded=" + responseNeeded + " offset=" + offset);
            if (CHAR_WRITE_UUID.equals(uuid)) {
                if (preparedWrite) {
                    appendPrepared(device, uuid, value);
                } else if (value != null && value.length > 0) {
                    dispatchClipboardPayload(value);
                }
                if (responseNeeded) {
                    gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, value);
                }
            } else if (CHAR_NOTIF_UUID.equals(uuid)) {
                if (preparedWrite) {
                    appendPrepared(device, uuid, value);
                } else if (value != null && value.length > 0) {
                    dispatchNotifCommand(device, value);
                }
                if (responseNeeded) {
                    gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, value);
                }
            } else if (CHAR_CONTROL_UUID.equals(uuid)) {
                if (value != null && value.length > 0 && adbCommandListener != null) {
                    Log.i(TAG, "ADB command 0x" + String.format("%02x", value[0])
                            + " received on CB04 from " + (device != null ? device.getAddress() : "unknown"));
                    adbCommandListener.onAdbCommand(value);
                }
                if (responseNeeded) {
                    gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, value);
                }
            } else if (CHAR_IMAGE_UUID.equals(uuid)) {
                if (value != null && value.length > 0) {
                    if (value[0] == 0x02) {
                        Log.i(TAG, "Image push port requested by Mac on CB05");
                        if (imagePushRequestedListener != null) {
                            imagePushRequestedListener.onImagePushRequested(device);
                        }
                    } else if (value[0] == 0x04 && value.length >= 2) {
                        boolean enabled = value[1] != 0x00;
                        Log.i(TAG, "Screenshot auto-sync toggled via CB05 -> " + enabled);
                        if (screenshotSyncToggleListener != null) {
                            handler.post(() -> screenshotSyncToggleListener.onScreenshotSyncToggled(enabled));
                        }
                    } else if (value[0] == 0x05 && value.length >= 2) {
                        boolean enabled = value[1] != 0x00;
                        Log.i(TAG, "Clipboard image sync toggled via CB05 -> " + enabled);
                        if (clipboardImageSyncToggleListener != null) {
                            handler.post(() -> clipboardImageSyncToggleListener.onClipboardImageSyncToggled(enabled));
                        }
                    }
                }
                if (responseNeeded) {
                    gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, value);
                }
            } else if (responseNeeded) {
                gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_FAILURE, offset, null);
            }
        }

        @Override
        public void onExecuteWrite(BluetoothDevice device, int requestId, boolean execute) {
            Log.i(TAG, "onExecuteWrite called: execute=" + execute + " device=" + (device != null ? device.getAddress() : "null"));
            if (!isAuthorized()) {
                takePrepared(device, false, new UUID[1]);
                gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_INSUFFICIENT_AUTHENTICATION, 0, null);
                return;
            }
            UUID[] outUuid = new UUID[1];
            byte[] data = takePrepared(device, execute, outUuid);
            if (data != null) {
                if (CHAR_NOTIF_UUID.equals(outUuid[0])) {
                    dispatchNotifCommand(device, data);
                } else {
                    dispatchClipboardPayload(data);
                }
            }
            gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null);
        }

        private Set<BluetoothDevice> subscriptionSetFor(BluetoothGattDescriptor descriptor) {
            BluetoothGattCharacteristic parent = descriptor.getCharacteristic();
            if (parent == null) return null;
            UUID uuid = parent.getUuid();
            if (CHAR_CONTROL_UUID.equals(uuid)) return subscribedControlDevices;
            if (CHAR_IMAGE_UUID.equals(uuid)) return subscribedImageDevices;
            if (CHAR_NOTIF_UUID.equals(uuid)) return subscribedNotifDevices;
            if (CHAR_TELEMETRY_UUID.equals(uuid)) return subscribedTelemetryDevices;
            if (CHAR_LATEST_UUID.equals(uuid)) return subscribedClipDevices;
            return null;
        }

        @Override
        public void onDescriptorReadRequest(BluetoothDevice device, int requestId, int offset, BluetoothGattDescriptor descriptor) {
            if (CLIENT_CONFIG_DESC_UUID.equals(descriptor.getUuid())) {
                Set<BluetoothDevice> targetSet = subscriptionSetFor(descriptor);
                boolean subscribed;
                synchronized (BleClipboardServer.this) {
                    subscribed = targetSet != null && targetSet.contains(device);
                }
                byte[] response = subscribed ? BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE : BluetoothGattDescriptor.DISABLE_NOTIFICATION_VALUE;
                gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, response);
            } else {
                gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_FAILURE, offset, null);
            }
        }

        @Override
        public void onDescriptorWriteRequest(BluetoothDevice device, int requestId, BluetoothGattDescriptor descriptor, boolean preparedWrite, boolean responseNeeded, int offset, byte[] value) {
            noteMacContact(device);
            if (!isAuthorized()) {
                if (responseNeeded) {
                    gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_INSUFFICIENT_AUTHENTICATION, offset, null);
                }
                return;
            }
            if (CLIENT_CONFIG_DESC_UUID.equals(descriptor.getUuid())) {
                Set<BluetoothDevice> targetSet = subscriptionSetFor(descriptor);
                boolean enable = Arrays.equals(value, BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE);
                boolean notifyNotifSub = false;
                boolean hasNotifSubsNow = false;
                boolean notifyImageSub = false;
                boolean notifyClipSub = false;
                boolean notifyTelemetrySub = false;
                synchronized (BleClipboardServer.this) {
                    if (targetSet != null) {
                        // Subscription kind by characteristic UUID (same mapping
                        // as subscriptionSetFor), not Set identity.
                        UUID parentUuid = descriptor.getCharacteristic().getUuid();
                        boolean isNotif = CHAR_NOTIF_UUID.equals(parentUuid);
                        boolean hadNotif = isNotif && !subscribedNotifDevices.isEmpty();
                        if (enable) {
                            targetSet.add(device);
                        } else {
                            targetSet.remove(device);
                        }
                        if (isNotif) {
                            hasNotifSubsNow = !subscribedNotifDevices.isEmpty();
                            notifyNotifSub = (hadNotif != hasNotifSubsNow) || enable;
                        }
                        if (CHAR_IMAGE_UUID.equals(parentUuid) && enable) {
                            notifyImageSub = true;
                        }
                        if (CHAR_LATEST_UUID.equals(parentUuid) && enable) {
                            notifyClipSub = true;
                        }
                        if (CHAR_TELEMETRY_UUID.equals(parentUuid) && enable) {
                            notifyTelemetrySub = true;
                        }
                    }
                }
                if (notifyNotifSub && notifSubscriptionListener != null) {
                    final boolean finalSubs = hasNotifSubsNow;
                    handler.post(() -> notifSubscriptionListener.onNotifSubscriptionChanged(finalSubs));
                }
                if (notifyImageSub && imageSubscriptionListener != null) {
                    handler.post(() -> imageSubscriptionListener.onImageSubscribed(device));
                }
                if (notifyClipSub && clipSubscriptionListener != null) {
                    handler.post(() -> clipSubscriptionListener.onClipSubscribed(device));
                }
                if (notifyTelemetrySub && telemetrySubscriptionListener != null) {
                    handler.post(() -> telemetrySubscriptionListener.onTelemetrySubscribed(device));
                }
                if (responseNeeded) {
                    gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, value);
                }
            } else if (responseNeeded) {
                gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_FAILURE, offset, null);
            }
        }

        @Override
        public void onMtuChanged(BluetoothDevice device, int mtu) {
            Log.i(TAG, "MTU changed for " + device.getAddress() + " -> " + mtu);
            synchronized (BleClipboardServer.this) {
                deviceMtus.put(device, mtu);
            }
        }
    };
}
