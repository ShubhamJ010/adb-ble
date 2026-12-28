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
abstract class BleClipboardServerDispatch extends BleClipboardServerGattState {
    synchronized void dropPendingReads(BluetoothDevice device) {
        if (device == null) {
            pendingClipReads.clear();
        } else {
            pendingClipReads.removeIf(r -> device.equals(r.device));
        }
        if (pendingClipReads.isEmpty()) {
            handler.removeCallbacks(pendingReadTimeout);
        }
    }
    boolean parkClipReadIfNeeded(BluetoothDevice device, int requestId, int offset) {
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
    void dispatchNotifCommand(BluetoothDevice device, byte[] value) {
        if (value == null || value.length == 0 || notifCommandListener == null) return;
        byte opcode = value[0];
        byte[] body = value.length > 1 ? Arrays.copyOfRange(value, 1, value.length) : new byte[0];
        // Off the GATT callback thread: decode + notification IPC must not
        // run inline before sendResponse (Android stays cheap).
        handler.post(() -> notifCommandListener.onNotifCommand(device, opcode, body));
    }
    static String preview(String text) {
        return text.length() > 30 ? text.substring(0, 30) + "..." : text;
    }
    void dispatchClipboardPayload(byte[] value) {
        if (value == null || value.length == 0) return;
        String text = new String(value, StandardCharsets.UTF_8);
        if (text.trim().isEmpty()) return;
        Log.i(TAG, "Received clipboard text from Mac (" + text.length() + " chars): " + preview(text));
        if (clipReceivedListener != null) {
            clipReceivedListener.onClipReceived(text);
        }
    }
    void noteMacContact(BluetoothDevice device) {
        if (device != null) connectedDevice = device;
        lastMacContact = System.currentTimeMillis();
    }
    void armStaleLinkWatchdog() {
        handler.removeCallbacks(staleLinkWatchdog);
        handler.postDelayed(staleLinkWatchdog, MAC_SILENCE_TIMEOUT_MS);
    }
    static byte[] buildAdbControlPayload(byte status, int port, String ip) {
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
    synchronized boolean clearSubscriptionsFor(BluetoothDevice device) {
        subscribedClipDevices.remove(device);
        subscribedControlDevices.remove(device);
        subscribedImageDevices.remove(device);
        subscribedTelemetryDevices.remove(device);
        boolean notifChanged = false;
        if (subscribedNotifDevices.remove(device)) {
            notifChanged = subscribedNotifDevices.isEmpty();
        }
        deviceMtus.remove(device);
        return notifChanged;
    }
    void handleDeviceConnected(BluetoothDevice device) {
        noteMacContact(device);
        armStaleLinkWatchdog();
        Log.i(TAG, "Device connected: " + (device != null ? device.getAddress() : "null"));
        if (connectionStateListener != null) {
            connectionStateListener.onConnected(device);
        }
    }
    void handleClipRead(BluetoothDevice device, int requestId, int offset) {
        if (offset == 0 && parkClipReadIfNeeded(device, requestId, offset)) {
            return;
        }
        byte[] slice = clipReadSlice(offset);
        if (slice == null) {
            gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_INVALID_OFFSET, offset, null);
        } else {
            gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, slice);
        }
    }
}
