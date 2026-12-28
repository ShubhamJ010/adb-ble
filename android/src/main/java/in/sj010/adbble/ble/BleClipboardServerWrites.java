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
abstract class BleClipboardServerWrites extends BleClipboardServerRequests {
    boolean dispatchCharacteristicWrite(BluetoothDevice device, UUID uuid,
                                                boolean preparedWrite, byte[] value) {
        if (CHAR_WRITE_UUID.equals(uuid)) {
            if (preparedWrite) {
                appendPrepared(device, uuid, value);
            } else if (value != null && value.length > 0) {
                dispatchClipboardPayload(value);
            }
            return true;
        }
        if (CHAR_NOTIF_UUID.equals(uuid)) {
            if (preparedWrite) {
                appendPrepared(device, uuid, value);
            } else if (value != null && value.length > 0) {
                dispatchNotifCommand(device, value);
            }
            return true;
        }
        if (CHAR_CONTROL_UUID.equals(uuid)) {
            handleAdbWrite(device, value);
            return true;
        }
        if (CHAR_IMAGE_UUID.equals(uuid)) {
            handleImageWrite(device, value);
            return true;
        }
        return false;
    }
    Set<BluetoothDevice> subscriptionSetFor(BluetoothGattDescriptor descriptor) {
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
    synchronized SubscriptionChange applySubscriptionChange(BluetoothDevice device,
            Set<BluetoothDevice> targetSet, boolean enable, UUID parentUuid) {
        SubscriptionChange change = new SubscriptionChange();
        if (targetSet == null) return change;
        boolean isNotif = CHAR_NOTIF_UUID.equals(parentUuid);
        boolean hadNotif = isNotif && !subscribedNotifDevices.isEmpty();
        if (enable) {
            targetSet.add(device);
        } else {
            targetSet.remove(device);
        }
        if (isNotif) {
            change.hasNotifSubsNow = !subscribedNotifDevices.isEmpty();
            change.notifyNotifSub = (hadNotif != change.hasNotifSubsNow) || enable;
        }
        if (CHAR_IMAGE_UUID.equals(parentUuid) && enable) change.notifyImageSub = true;
        if (CHAR_LATEST_UUID.equals(parentUuid) && enable) change.notifyClipSub = true;
        if (CHAR_TELEMETRY_UUID.equals(parentUuid) && enable) change.notifyTelemetrySub = true;
        return change;
    }
    BluetoothGattService buildService() {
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
    void handleDescriptorRead(BluetoothDevice device, int requestId, int offset,
                                      BluetoothGattDescriptor descriptor) {
        if (!CLIENT_CONFIG_DESC_UUID.equals(descriptor.getUuid())) {
            gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_FAILURE, offset, null);
            return;
        }
        Set<BluetoothDevice> targetSet = subscriptionSetFor(descriptor);
        boolean subscribed;
        synchronized (this) {
            subscribed = targetSet != null && targetSet.contains(device);
        }
        byte[] response = subscribed
                ? BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
                : BluetoothGattDescriptor.DISABLE_NOTIFICATION_VALUE;
        gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, response);
    }
    public void setClipReceivedListener(OnClipReceivedListener listener) {
        this.clipReceivedListener = listener;
    }
}
