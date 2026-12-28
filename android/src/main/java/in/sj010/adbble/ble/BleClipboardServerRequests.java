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
abstract class BleClipboardServerRequests extends BleClipboardServerDispatch {
    void handleDeviceDisconnected(BluetoothDevice device) {
        if (device != null && device.equals(connectedDevice)) connectedDevice = null;
        handler.removeCallbacks(staleLinkWatchdog);
        dropPendingReads(device);
        if (clearSubscriptionsFor(device) && notifSubscriptionListener != null) {
            notifSubscriptionListener.onNotifSubscriptionChanged(false);
        }
        dropPrepared(device);
        Log.i(TAG, "Device disconnected: " + (device != null ? device.getAddress() : "null"));
        if (connectionStateListener != null) {
            connectionStateListener.onDisconnected(device);
        }
    }
    byte[] readCharacteristicPayload(UUID uuid) {
        if (CHAR_HISTORY_UUID.equals(uuid)) {
            return history.getPageCbor(0L, 0L, 0, Long.MAX_VALUE, Long.MAX_VALUE);
        }
        if (CHAR_CONTROL_UUID.equals(uuid)) {
            return buildAdbControlPayload(lastAdbStatus, lastAdbPort, lastAdbIp);
        }
        if (CHAR_IMAGE_UUID.equals(uuid)) {
            return lastImagePayload != null ? lastImagePayload : new byte[]{0x00};
        }
        if (CHAR_NOTIF_UUID.equals(uuid)) {
            return notifConfigProvider != null ? notifConfigProvider.getNotifConfigCbor() : new byte[0];
        }
        if (CHAR_TELEMETRY_UUID.equals(uuid)) {
            return telemetryProvider != null ? telemetryProvider.getTelemetryCbor() : new byte[0];
        }
        return new byte[0];
    }
    void handleAdbWrite(BluetoothDevice device, byte[] value) {
        if (value == null || value.length == 0 || adbCommandListener == null) return;
        Log.i(TAG, "ADB command 0x" + String.format("%02x", value[0])
                + " received on CB04 from " + (device != null ? device.getAddress() : "unknown"));
        adbCommandListener.onAdbCommand(value);
    }
    void handleImageWrite(BluetoothDevice device, byte[] value) {
        if (value == null || value.length == 0) return;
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
    /** Closes the GATT server and drops all per-device state. Returns true if one was open. */
    synchronized boolean closeServer() {
        boolean hadServer = gattServer != null;
        if (hadServer) {
            try {
                gattServer.close();
            } catch (RuntimeException e) {
                Log.w(TAG, "GATT server close failed", e);
            }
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
        clearPrepared();
        handler.removeCallbacks(staleLinkWatchdog);
        dropPendingReads(null);
        connectedDevice = null;
        lastMacContact = 0;
        return hadServer;
    }
    static BluetoothGattDescriptor cccd() {
        return new BluetoothGattDescriptor(
                CLIENT_CONFIG_DESC_UUID,
                BluetoothGattDescriptor.PERMISSION_READ | BluetoothGattDescriptor.PERMISSION_WRITE
        );
    }
}
