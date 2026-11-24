package in.sj010.adbble;

import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothDevice;
import android.bluetooth.BluetoothGatt;
import android.bluetooth.BluetoothGattCharacteristic;
import android.bluetooth.BluetoothGattDescriptor;
import android.bluetooth.BluetoothGattServer;
import android.bluetooth.BluetoothGattServerCallback;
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
import java.util.Arrays;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Map;
import java.util.Set;
import java.util.UUID;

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
    public static final UUID CLIENT_CONFIG_DESC_UUID = UUID.fromString("00002902-0000-1000-8000-00805F9B34FB");

    public static final byte STATUS_ADB_OK = 0x01;
    public static final byte STATUS_ADB_NO_SHIZUKU = 0x02;
    public static final byte STATUS_ADB_ERROR = 0x03;
    public static final byte STATUS_ADB_NO_WIFI = 0x04;

    public interface OnClipReceivedListener {
        void onClipReceived(String text);
    }
    private OnClipReceivedListener clipReceivedListener;

    public interface OnAdbRequestListener {
        void onAdbRequested();
    }
    private OnAdbRequestListener adbRequestListener;

    public void setAdbRequestListener(OnAdbRequestListener listener) {
        this.adbRequestListener = listener;
    }

    public interface OnImagePushRequestedListener {
        void onImagePushRequested(BluetoothDevice device);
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
    private volatile byte lastAdbStatus = 0;
    private volatile int lastAdbPort = 0;
    private volatile String lastAdbIp = null;
    private volatile byte[] lastImagePayload = null;
    private int notifChunkSeq = 0;

    private final Set<BluetoothDevice> subscribedClipDevices = new HashSet<>();
    private final Set<BluetoothDevice> subscribedControlDevices = new HashSet<>();
    private final Set<BluetoothDevice> subscribedImageDevices = new HashSet<>();
    private final Set<BluetoothDevice> subscribedNotifDevices = new HashSet<>();
    private final Map<BluetoothDevice, Integer> deviceMtus = new HashMap<>();
    /** Long (prepared) writes still being assembled, per device. */
    private final Map<BluetoothDevice, ByteArrayOutputStream> preparedBuffers = new HashMap<>();
    private final Map<BluetoothDevice, UUID> preparedCharUuids = new HashMap<>();
    private final Object preparedLock = new Object();

    public BleClipboardServer(Context context, ClipboardHistory history) {
        this.context = context;
        this.history = history;
        this.bluetoothManager = (BluetoothManager) context.getSystemService(Context.BLUETOOTH_SERVICE);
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

            BluetoothGattService service = new BluetoothGattService(SERVICE_UUID, BluetoothGattService.SERVICE_TYPE_PRIMARY);

            // 1. Latest Clip (Read + Notify)
            charLatest = new BluetoothGattCharacteristic(
                    CHAR_LATEST_UUID,
                    BluetoothGattCharacteristic.PROPERTY_READ | BluetoothGattCharacteristic.PROPERTY_NOTIFY,
                    BluetoothGattCharacteristic.PERMISSION_READ
            );
            BluetoothGattDescriptor cccd = new BluetoothGattDescriptor(
                    CLIENT_CONFIG_DESC_UUID,
                    BluetoothGattDescriptor.PERMISSION_READ | BluetoothGattDescriptor.PERMISSION_WRITE
            );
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

            // 4. ADB Enhancement Control (Write, Notify, Read)
            charControl = new BluetoothGattCharacteristic(
                    CHAR_CONTROL_UUID,
                    BluetoothGattCharacteristic.PROPERTY_READ | BluetoothGattCharacteristic.PROPERTY_WRITE
                            | BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE | BluetoothGattCharacteristic.PROPERTY_NOTIFY,
                    BluetoothGattCharacteristic.PERMISSION_READ | BluetoothGattCharacteristic.PERMISSION_WRITE
            );
            BluetoothGattDescriptor controlCccd = new BluetoothGattDescriptor(
                    CLIENT_CONFIG_DESC_UUID,
                    BluetoothGattDescriptor.PERMISSION_READ | BluetoothGattDescriptor.PERMISSION_WRITE
            );
            charControl.addDescriptor(controlCccd);
            service.addCharacteristic(charControl);

            // 5. Image Sync Notification & Trigger (CB05)
            charImage = new BluetoothGattCharacteristic(
                    CHAR_IMAGE_UUID,
                    BluetoothGattCharacteristic.PROPERTY_READ | BluetoothGattCharacteristic.PROPERTY_WRITE
                            | BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE | BluetoothGattCharacteristic.PROPERTY_NOTIFY,
                    BluetoothGattCharacteristic.PERMISSION_READ | BluetoothGattCharacteristic.PERMISSION_WRITE
            );
            BluetoothGattDescriptor imageCccd = new BluetoothGattDescriptor(
                    CLIENT_CONFIG_DESC_UUID,
                    BluetoothGattDescriptor.PERMISSION_READ | BluetoothGattDescriptor.PERMISSION_WRITE
            );
            charImage.addDescriptor(imageCccd);
            service.addCharacteristic(charImage);

            // 6. Notification Forwarding & Media/Call Control (CB06)
            charNotif = new BluetoothGattCharacteristic(
                    CHAR_NOTIF_UUID,
                    BluetoothGattCharacteristic.PROPERTY_READ | BluetoothGattCharacteristic.PROPERTY_WRITE
                            | BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE | BluetoothGattCharacteristic.PROPERTY_NOTIFY,
                    BluetoothGattCharacteristic.PERMISSION_READ | BluetoothGattCharacteristic.PERMISSION_WRITE
            );
            BluetoothGattDescriptor notifCccd = new BluetoothGattDescriptor(
                    CLIENT_CONFIG_DESC_UUID,
                    BluetoothGattDescriptor.PERMISSION_READ | BluetoothGattDescriptor.PERMISSION_WRITE
            );
            charNotif.addDescriptor(notifCccd);
            service.addCharacteristic(charNotif);

            gattServer.addService(service);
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

    private void dispatchNotifCommand(BluetoothDevice device, byte[] value) {
        if (value == null || value.length == 0 || notifCommandListener == null) return;
        byte opcode = value[0];
        byte[] body = value.length > 1 ? Arrays.copyOfRange(value, 1, value.length) : new byte[0];
        notifCommandListener.onNotifCommand(device, opcode, body);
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
        subscribedClipDevices.clear();
        subscribedControlDevices.clear();
        subscribedImageDevices.clear();
        subscribedNotifDevices.clear();
        deviceMtus.clear();
        synchronized (preparedLock) {
            preparedBuffers.clear();
            preparedCharUuids.clear();
        }
        return hadServer;
    }

    public synchronized boolean hasNotifSubscribers() {
        return !subscribedNotifDevices.isEmpty();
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
            int mtu = deviceMtus.containsKey(device) ? deviceMtus.get(device) : 185;
            int maxAtt = Math.max(20, mtu - 3);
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
        try {
            charNotif.setValue(packet);
            if (Build.VERSION.SDK_INT >= 33) {
                gattServer.notifyCharacteristicChanged(device, charNotif, false, packet);
            } else {
                gattServer.notifyCharacteristicChanged(device, charNotif, false);
            }
        } catch (Exception e) {
            Log.w(TAG, "Failed CB06 notify to " + device.getAddress(), e);
        }
    }

    public synchronized void notifyAdbResult(byte status, int port) {
        notifyAdbResult(status, port, null);
    }

    public synchronized void notifyAdbResult(byte status, int port, String ip) {
        lastAdbStatus = status;
        lastAdbPort = port;
        lastAdbIp = ip;
        if (gattServer == null || charControl == null || subscribedControlDevices.isEmpty()) {
            return;
        }

        byte[] payload = buildAdbControlPayload(status, port, ip);
        charControl.setValue(payload);

        for (BluetoothDevice device : subscribedControlDevices) {
            try {
                if (Build.VERSION.SDK_INT >= 33) {
                    gattServer.notifyCharacteristicChanged(device, charControl, false, payload);
                } else {
                    gattServer.notifyCharacteristicChanged(device, charControl, false);
                }
                Log.i(TAG, "Notified ADB result (status=" + status + ", ip=" + ip + ", port=" + port + ") to " + device.getAddress());
            } catch (Exception e) {
                Log.w(TAG, "Failed to notify ADB result to " + device.getAddress(), e);
            }
        }
    }

    private static byte[] buildAdbControlPayload(byte status, int port, String ip) {
        if (ip != null && !ip.isEmpty() && !"0.0.0.0".equals(ip)) {
            try {
                byte[] addr = java.net.InetAddress.getByName(ip).getAddress();
                if (addr.length == 4) {
                    return new byte[]{
                            status,
                            (byte) ((port >> 8) & 0xFF),
                            (byte) (port & 0xFF),
                            addr[0], addr[1], addr[2], addr[3]
                    };
                }
            } catch (Exception ignored) {}
        }
        return new byte[]{
                status,
                (byte) ((port >> 8) & 0xFF),
                (byte) (port & 0xFF)
        };
    }

    public synchronized boolean isAlive() {
        return gattServer != null;
    }

    public synchronized void notifyNewClip(String clip) {
        if (gattServer == null || charLatest == null || subscribedClipDevices.isEmpty()) {
            return;
        }

        byte[] payload = clip.getBytes(StandardCharsets.UTF_8);
        charLatest.setValue(payload);

        for (BluetoothDevice device : subscribedClipDevices) {
            try {
                if (Build.VERSION.SDK_INT >= 33) {
                    gattServer.notifyCharacteristicChanged(device, charLatest, false, payload);
                } else {
                    gattServer.notifyCharacteristicChanged(device, charLatest, false);
                }
            } catch (Exception e) {
                Log.w(TAG, "Failed to notify device: " + device.getAddress(), e);
            }
        }
    }

    public synchronized void notifyImageAvailable(int port, int size, byte[] sha256Bytes) {
        // [Action: 0x01][Port (2B BE)][Size (4B BE)][SHA256 (32B)]
        byte[] payload = new byte[1 + 2 + 4 + 32];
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
        lastImagePayload = payload;

        if (gattServer == null || charImage == null || subscribedImageDevices.isEmpty()) {
            return;
        }

        charImage.setValue(payload);
        for (BluetoothDevice device : subscribedImageDevices) {
            try {
                if (Build.VERSION.SDK_INT >= 33) {
                    gattServer.notifyCharacteristicChanged(device, charImage, false, payload);
                } else {
                    gattServer.notifyCharacteristicChanged(device, charImage, false);
                }
                Log.i(TAG, "Notified image available (port=" + port + ", size=" + size + ") to " + device.getAddress());
            } catch (Exception e) {
                Log.w(TAG, "Failed notifying image to " + device.getAddress(), e);
            }
        }
    }

    public synchronized void notifyImageServerReady(BluetoothDevice targetDevice, int port) {
        if (gattServer == null || charImage == null) return;
        byte[] payload = new byte[]{
                0x03, // Action: Server Ready
                (byte) ((port >> 8) & 0xFF),
                (byte) (port & 0xFF)
        };
        charImage.setValue(payload);
        Set<BluetoothDevice> targets = targetDevice != null ?
                java.util.Collections.singleton(targetDevice) : subscribedImageDevices;
        for (BluetoothDevice device : targets) {
            try {
                if (Build.VERSION.SDK_INT >= 33) {
                    gattServer.notifyCharacteristicChanged(device, charImage, false, payload);
                } else {
                    gattServer.notifyCharacteristicChanged(device, charImage, false);
                }
                Log.i(TAG, "Notified image server ready on port " + port + " to " + device.getAddress());
            } catch (Exception ignored) {}
        }
    }

    private final BluetoothGattServerCallback gattServerCallback = new BluetoothGattServerCallback() {
        @Override
        public void onConnectionStateChange(BluetoothDevice device, int status, int newState) {
            Log.i(TAG, "onConnectionStateChange: device=" + (device != null ? device.getAddress() : "null")
                    + " status=" + status + " newState=" + newState);
            if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                boolean notifSubChanged = false;
                synchronized (BleClipboardServer.this) {
                    subscribedClipDevices.remove(device);
                    subscribedControlDevices.remove(device);
                    subscribedImageDevices.remove(device);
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
                Log.i(TAG, "Device connected: " + (device != null ? device.getAddress() : "null"));
                if (connectionStateListener != null) {
                    connectionStateListener.onConnected(device);
                }
            }
        }

        @Override
        public void onCharacteristicReadRequest(BluetoothDevice device, int requestId, int offset, BluetoothGattCharacteristic characteristic) {
            UUID uuid = characteristic.getUuid();
            byte[] fullData = new byte[0];

            if (CHAR_LATEST_UUID.equals(uuid)) {
                fullData = history.getTop().getBytes(StandardCharsets.UTF_8);
            } else if (CHAR_HISTORY_UUID.equals(uuid)) {
                fullData = history.getFormattedHistory().getBytes(StandardCharsets.UTF_8);
            } else if (CHAR_CONTROL_UUID.equals(uuid)) {
                fullData = buildAdbControlPayload(lastAdbStatus, lastAdbPort, lastAdbIp);
            } else if (CHAR_IMAGE_UUID.equals(uuid)) {
                fullData = lastImagePayload != null ? lastImagePayload : new byte[]{0x00};
            } else if (CHAR_NOTIF_UUID.equals(uuid)) {
                fullData = notifConfigProvider != null ? notifConfigProvider.getNotifConfigCbor() : new byte[0];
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
            UUID uuid = characteristic.getUuid();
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
                if (value != null && value.length > 0 && value[0] == 0x01) {
                    Log.i(TAG, "ADB request command received on CB04 from " + (device != null ? device.getAddress() : "unknown"));
                    if (adbRequestListener != null) {
                        adbRequestListener.onAdbRequested();
                    }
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
                            screenshotSyncToggleListener.onScreenshotSyncToggled(enabled);
                        }
                    } else if (value[0] == 0x05 && value.length >= 2) {
                        boolean enabled = value[1] != 0x00;
                        Log.i(TAG, "Clipboard image sync toggled via CB05 -> " + enabled);
                        if (clipboardImageSyncToggleListener != null) {
                            clipboardImageSyncToggleListener.onClipboardImageSyncToggled(enabled);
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

        @Override
        public void onDescriptorReadRequest(BluetoothDevice device, int requestId, int offset, BluetoothGattDescriptor descriptor) {
            if (CLIENT_CONFIG_DESC_UUID.equals(descriptor.getUuid())) {
                BluetoothGattCharacteristic parent = descriptor.getCharacteristic();
                boolean isControl = parent != null && CHAR_CONTROL_UUID.equals(parent.getUuid());
                boolean isImage = parent != null && CHAR_IMAGE_UUID.equals(parent.getUuid());
                boolean isNotif = parent != null && CHAR_NOTIF_UUID.equals(parent.getUuid());
                boolean subscribed;
                synchronized (BleClipboardServer.this) {
                    if (isControl) {
                        subscribed = subscribedControlDevices.contains(device);
                    } else if (isImage) {
                        subscribed = subscribedImageDevices.contains(device);
                    } else if (isNotif) {
                        subscribed = subscribedNotifDevices.contains(device);
                    } else {
                        subscribed = subscribedClipDevices.contains(device);
                    }
                }
                byte[] response = subscribed ? BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE : BluetoothGattDescriptor.DISABLE_NOTIFICATION_VALUE;
                gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, response);
            } else {
                gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_FAILURE, offset, null);
            }
        }

        @Override
        public void onDescriptorWriteRequest(BluetoothDevice device, int requestId, BluetoothGattDescriptor descriptor, boolean preparedWrite, boolean responseNeeded, int offset, byte[] value) {
            if (CLIENT_CONFIG_DESC_UUID.equals(descriptor.getUuid())) {
                BluetoothGattCharacteristic parent = descriptor.getCharacteristic();
                boolean isControl = parent != null && CHAR_CONTROL_UUID.equals(parent.getUuid());
                boolean isImage = parent != null && CHAR_IMAGE_UUID.equals(parent.getUuid());
                boolean isNotif = parent != null && CHAR_NOTIF_UUID.equals(parent.getUuid());
                boolean enable = Arrays.equals(value, BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE);
                boolean notifyNotifSub = false;
                boolean hasNotifSubsNow = false;
                synchronized (BleClipboardServer.this) {
                    if (isControl) {
                        if (enable) {
                            subscribedControlDevices.add(device);
                            Log.i(TAG, "Device subscribed to ADB control notifications: " + device.getAddress());
                        } else {
                            subscribedControlDevices.remove(device);
                            Log.i(TAG, "Device unsubscribed from ADB control: " + device.getAddress());
                        }
                    } else if (isImage) {
                        if (enable) {
                            subscribedImageDevices.add(device);
                            Log.i(TAG, "Device subscribed to Image notifications: " + device.getAddress());
                        } else {
                            subscribedImageDevices.remove(device);
                            Log.i(TAG, "Device unsubscribed from Image notifications: " + device.getAddress());
                        }
                    } else if (isNotif) {
                        boolean had = !subscribedNotifDevices.isEmpty();
                        if (enable) {
                            subscribedNotifDevices.add(device);
                            Log.i(TAG, "Device subscribed to CB06 notif forwarding: " + device.getAddress());
                        } else {
                            subscribedNotifDevices.remove(device);
                            Log.i(TAG, "Device unsubscribed from CB06 notif forwarding: " + device.getAddress());
                        }
                        hasNotifSubsNow = !subscribedNotifDevices.isEmpty();
                        notifyNotifSub = (had != hasNotifSubsNow) || enable;
                    } else {
                        if (enable) {
                            subscribedClipDevices.add(device);
                            Log.i(TAG, "Device subscribed to clipboard notifications: " + device.getAddress());
                        } else {
                            subscribedClipDevices.remove(device);
                            Log.i(TAG, "Device unsubscribed from clipboard: " + device.getAddress());
                        }
                    }
                }
                if (notifyNotifSub && notifSubscriptionListener != null) {
                    final boolean finalSubs = hasNotifSubsNow;
                    handler.post(() -> notifSubscriptionListener.onNotifSubscriptionChanged(finalSubs));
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
