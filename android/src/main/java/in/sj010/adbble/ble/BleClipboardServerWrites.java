package in.sj010.adbble.ble;

import android.bluetooth.BluetoothDevice;
import android.bluetooth.BluetoothGatt;
import android.bluetooth.BluetoothGattCharacteristic;
import android.bluetooth.BluetoothGattDescriptor;
import android.bluetooth.BluetoothGattService;

import java.util.Set;
import java.util.UUID;

final class BleClipboardServerWrites {
    private final BleClipboardServerGattState state;
    private final BleClipboardServerDispatch dispatch;
    private final BleClipboardServerRequests requests;

    BleClipboardServerWrites(BleClipboardServerGattState state,
                             BleClipboardServerDispatch dispatch,
                             BleClipboardServerRequests requests) {
        this.state = state;
        this.dispatch = dispatch;
        this.requests = requests;
    }

    boolean dispatchCharacteristicWrite(BluetoothDevice device, UUID uuid,
                                        boolean preparedWrite, byte[] value) {
        if (BleClipboardServerGattState.CHAR_WRITE_UUID.equals(uuid)) {
            if (preparedWrite) {
                state.appendPrepared(device, uuid, value);
            } else if (value != null && value.length > 0) {
                dispatch.dispatchClipboardPayload(value);
            }
            return true;
        }
        if (BleClipboardServerGattState.CHAR_NOTIF_UUID.equals(uuid)) {
            if (preparedWrite) {
                state.appendPrepared(device, uuid, value);
            } else if (value != null && value.length > 0) {
                dispatch.dispatchNotifCommand(device, value);
            }
            return true;
        }
        if (BleClipboardServerGattState.CHAR_CONTROL_UUID.equals(uuid)) {
            requests.handleAdbWrite(device, value);
            return true;
        }
        if (BleClipboardServerGattState.CHAR_IMAGE_UUID.equals(uuid)) {
            requests.handleImageWrite(device, value);
            return true;
        }
        return false;
    }
    Set<BluetoothDevice> subscriptionSetFor(BluetoothGattDescriptor descriptor) {
        BluetoothGattCharacteristic parent = descriptor.getCharacteristic();
        if (parent == null) return null;
        UUID uuid = parent.getUuid();
        if (BleClipboardServerGattState.CHAR_CONTROL_UUID.equals(uuid)) return state.subscribedControlDevices;
        if (BleClipboardServerGattState.CHAR_IMAGE_UUID.equals(uuid)) return state.subscribedImageDevices;
        if (BleClipboardServerGattState.CHAR_NOTIF_UUID.equals(uuid)) return state.subscribedNotifDevices;
        if (BleClipboardServerGattState.CHAR_TELEMETRY_UUID.equals(uuid)) return state.subscribedTelemetryDevices;
        if (BleClipboardServerGattState.CHAR_LATEST_UUID.equals(uuid)) return state.subscribedClipDevices;
        return null;
    }
    BleClipboardServerGattState.SubscriptionChange applySubscriptionChange(BluetoothDevice device,
            Set<BluetoothDevice> targetSet, boolean enable, UUID parentUuid) {
        synchronized (state) {
            BleClipboardServerGattState.SubscriptionChange change =
                    new BleClipboardServerGattState.SubscriptionChange();
            if (targetSet == null) return change;
            boolean isNotif = BleClipboardServerGattState.CHAR_NOTIF_UUID.equals(parentUuid);
            boolean hadNotif = isNotif && !state.subscribedNotifDevices.isEmpty();
            if (enable) {
                targetSet.add(device);
            } else {
                targetSet.remove(device);
            }
            if (isNotif) {
                change.hasNotifSubsNow = !state.subscribedNotifDevices.isEmpty();
                change.notifyNotifSub = (hadNotif != change.hasNotifSubsNow) || enable;
            }
            if (BleClipboardServerGattState.CHAR_IMAGE_UUID.equals(parentUuid) && enable) change.notifyImageSub = true;
            if (BleClipboardServerGattState.CHAR_LATEST_UUID.equals(parentUuid) && enable) change.notifyClipSub = true;
            if (BleClipboardServerGattState.CHAR_TELEMETRY_UUID.equals(parentUuid) && enable) change.notifyTelemetrySub = true;
            return change;
        }
    }
    BluetoothGattService buildService() {
        BluetoothGattService service = new BluetoothGattService(
                BleClipboardServerGattState.SERVICE_UUID, BluetoothGattService.SERVICE_TYPE_PRIMARY);

        // 1. Latest Clip (Read + Notify)
        state.charLatest = new BluetoothGattCharacteristic(
                BleClipboardServerGattState.CHAR_LATEST_UUID,
                BluetoothGattCharacteristic.PROPERTY_READ | BluetoothGattCharacteristic.PROPERTY_NOTIFY,
                BluetoothGattCharacteristic.PERMISSION_READ
        );
        BluetoothGattDescriptor cccd = BleClipboardServerRequests.cccd();
        state.charLatest.addDescriptor(cccd);
        service.addCharacteristic(state.charLatest);

        // 2. History Dump (Read)
        state.charHistory = new BluetoothGattCharacteristic(
                BleClipboardServerGattState.CHAR_HISTORY_UUID,
                BluetoothGattCharacteristic.PROPERTY_READ,
                BluetoothGattCharacteristic.PERMISSION_READ
        );
        service.addCharacteristic(state.charHistory);

        // 3. Write Clip from Mac (Write)
        BluetoothGattCharacteristic charWrite = new BluetoothGattCharacteristic(
                BleClipboardServerGattState.CHAR_WRITE_UUID,
                BluetoothGattCharacteristic.PROPERTY_WRITE | BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE,
                BluetoothGattCharacteristic.PERMISSION_WRITE
        );
        service.addCharacteristic(charWrite);

        // 4. ADB Control (Write, Notify, Read)
        state.charControl = new BluetoothGattCharacteristic(
                BleClipboardServerGattState.CHAR_CONTROL_UUID,
                BluetoothGattCharacteristic.PROPERTY_READ | BluetoothGattCharacteristic.PROPERTY_WRITE
                        | BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE | BluetoothGattCharacteristic.PROPERTY_NOTIFY,
                BluetoothGattCharacteristic.PERMISSION_READ | BluetoothGattCharacteristic.PERMISSION_WRITE
        );
        BluetoothGattDescriptor controlCccd = BleClipboardServerRequests.cccd();
        state.charControl.addDescriptor(controlCccd);
        service.addCharacteristic(state.charControl);

        // 5. Image Sync Notification & Trigger (CB05)
        state.charImage = new BluetoothGattCharacteristic(
                BleClipboardServerGattState.CHAR_IMAGE_UUID,
                BluetoothGattCharacteristic.PROPERTY_READ | BluetoothGattCharacteristic.PROPERTY_WRITE
                        | BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE | BluetoothGattCharacteristic.PROPERTY_NOTIFY,
                BluetoothGattCharacteristic.PERMISSION_READ | BluetoothGattCharacteristic.PERMISSION_WRITE
        );
        BluetoothGattDescriptor imageCccd = BleClipboardServerRequests.cccd();
        state.charImage.addDescriptor(imageCccd);
        service.addCharacteristic(state.charImage);

        // 6. Notification Forwarding & Media/Call Control (CB06)
        state.charNotif = new BluetoothGattCharacteristic(
                BleClipboardServerGattState.CHAR_NOTIF_UUID,
                BluetoothGattCharacteristic.PROPERTY_READ | BluetoothGattCharacteristic.PROPERTY_WRITE
                        | BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE | BluetoothGattCharacteristic.PROPERTY_NOTIFY,
                BluetoothGattCharacteristic.PERMISSION_READ | BluetoothGattCharacteristic.PERMISSION_WRITE
        );
        BluetoothGattDescriptor notifCccd = BleClipboardServerRequests.cccd();
        state.charNotif.addDescriptor(notifCccd);
        service.addCharacteristic(state.charNotif);

        // 7. Device Telemetry (CB07: Read + Notify)
        state.charTelemetry = new BluetoothGattCharacteristic(
                BleClipboardServerGattState.CHAR_TELEMETRY_UUID,
                BluetoothGattCharacteristic.PROPERTY_READ | BluetoothGattCharacteristic.PROPERTY_NOTIFY,
                BluetoothGattCharacteristic.PERMISSION_READ
        );
        BluetoothGattDescriptor telemetryCccd = BleClipboardServerRequests.cccd();
        state.charTelemetry.addDescriptor(telemetryCccd);
        service.addCharacteristic(state.charTelemetry);

        return service;
    }
    void handleDescriptorRead(BluetoothDevice device, int requestId, int offset,
                              BluetoothGattDescriptor descriptor) {
        if (!BleClipboardServerGattState.CLIENT_CONFIG_DESC_UUID.equals(descriptor.getUuid())) {
            state.gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_FAILURE, offset, null);
            return;
        }
        Set<BluetoothDevice> targetSet = subscriptionSetFor(descriptor);
        boolean subscribed;
        synchronized (state) {
            subscribed = targetSet != null && targetSet.contains(device);
        }
        byte[] response = subscribed
                ? BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
                : BluetoothGattDescriptor.DISABLE_NOTIFICATION_VALUE;
        state.gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, response);
    }
}
