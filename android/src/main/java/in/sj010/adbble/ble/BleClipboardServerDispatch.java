package in.sj010.adbble.ble;

import android.bluetooth.BluetoothDevice;
import android.bluetooth.BluetoothGatt;
import android.util.Log;

import java.nio.charset.StandardCharsets;
import java.util.Arrays;

final class BleClipboardServerDispatch {
    private final BleClipboardServerGattState state;

    BleClipboardServerDispatch(BleClipboardServerGattState state) {
        this.state = state;
    }

    void dropPendingReads(BluetoothDevice device) {
        synchronized (state) {
            if (device == null) {
                state.pendingClipReads.clear();
            } else {
                state.pendingClipReads.removeIf(r -> device.equals(r.device));
            }
            if (state.pendingClipReads.isEmpty()) {
                state.handler.removeCallbacks(state.pendingReadTimeout);
            }
        }
    }
    boolean parkClipReadIfNeeded(BluetoothDevice device, int requestId, int offset) {
        BleClipboardServer.OnFreshClipRequest listener = state.freshClipRequest;
        if (listener == null) return false;
        BleClipboardServerGattState.PendingClipRead entry =
                new BleClipboardServerGattState.PendingClipRead(device, requestId, offset);
        boolean needLaunch;
        synchronized (state) {
            needLaunch = state.pendingClipReads.isEmpty();
            state.pendingClipReads.add(entry);
        }
        if (needLaunch) {
            state.handler.postDelayed(state.pendingReadTimeout, BleClipboardServerGattState.FRESH_CLIP_TIMEOUT_MS);
            state.dispatchOffUiThread(() -> listener.onFreshClipRequested(state::finishPendingReads));
        }
        return true;
    }
    void dispatchNotifCommand(BluetoothDevice device, byte[] value) {
        if (value == null || value.length == 0 || state.notifCommandListener == null) return;
        byte opcode = value[0];
        byte[] body = value.length > 1 ? Arrays.copyOfRange(value, 1, value.length) : new byte[0];
        // Off the GATT callback thread: decode + notification IPC must not
        // run inline before sendResponse (Android stays cheap).
        state.handler.post(() -> state.notifCommandListener.onNotifCommand(device, opcode, body));
    }
    static String preview(String text) {
        return text.length() > 30 ? text.substring(0, 30) + "..." : text;
    }
    void dispatchClipboardPayload(byte[] value) {
        if (value == null || value.length == 0) return;
        String text = new String(value, StandardCharsets.UTF_8);
        if (text.trim().isEmpty()) return;
        Log.i(BleClipboardServerGattState.TAG, "Received clipboard text from Mac (" + text.length() + " chars): " + preview(text));
        if (state.clipReceivedListener != null) {
            state.clipReceivedListener.onClipReceived(text);
        }
    }
    void noteMacContact(BluetoothDevice device) {
        if (device != null) state.connectedDevice = device;
        state.lastMacContact = System.currentTimeMillis();
    }
    void armStaleLinkWatchdog() {
        state.handler.removeCallbacks(state.staleLinkWatchdog);
        state.handler.postDelayed(state.staleLinkWatchdog, BleClipboardServerGattState.MAC_SILENCE_TIMEOUT_MS);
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
    boolean clearSubscriptionsFor(BluetoothDevice device) {
        synchronized (state) {
            state.subscribedClipDevices.remove(device);
            state.subscribedControlDevices.remove(device);
            state.subscribedImageDevices.remove(device);
            state.subscribedTelemetryDevices.remove(device);
            boolean notifChanged = false;
            if (state.subscribedNotifDevices.remove(device)) {
                notifChanged = state.subscribedNotifDevices.isEmpty();
            }
            state.deviceMtus.remove(device);
            return notifChanged;
        }
    }
    void handleDeviceConnected(BluetoothDevice device) {
        noteMacContact(device);
        armStaleLinkWatchdog();
        Log.i(BleClipboardServerGattState.TAG, "Device connected: " + (device != null ? device.getAddress() : "null"));
        if (state.connectionStateListener != null) {
            state.connectionStateListener.onConnected(device);
        }
    }
    void handleClipRead(BluetoothDevice device, int requestId, int offset) {
        if (offset == 0 && parkClipReadIfNeeded(device, requestId, offset)) {
            return;
        }
        byte[] slice = state.clipReadSlice(offset);
        if (slice == null) {
            state.gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_INVALID_OFFSET, offset, null);
        } else {
            state.gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, slice);
        }
    }
}
