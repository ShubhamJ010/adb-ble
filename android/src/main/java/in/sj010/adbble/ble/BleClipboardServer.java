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
public class BleClipboardServer extends BleClipboardServerResults {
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
    public BleClipboardServer(Context context, ClipboardHistory history) {
        this.context = context;
        this.history = history;
        this.bluetoothManager = (BluetoothManager) context.getSystemService(Context.BLUETOOTH_SERVICE);
    }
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
    public void setAuthCheck(AuthCheck check) {
        this.authCheck = check;
    }
    public void setTelemetryProvider(TelemetryProvider provider) {
        this.telemetryProvider = provider;
    }
    public void setTelemetrySubscriptionListener(OnTelemetrySubscriptionListener listener) {
        this.telemetrySubscriptionListener = listener;
    }
    public void setImageSubscriptionListener(OnImageSubscriptionListener listener) {
        this.imageSubscriptionListener = listener;
    }
    public void setClipSubscriptionListener(OnClipSubscriptionListener listener) {
        this.clipSubscriptionListener = listener;
    }
    public void setScreenshotSyncToggleListener(OnScreenshotSyncToggleListener listener) {
        this.screenshotSyncToggleListener = listener;
    }
    public void setClipboardImageSyncToggleListener(OnClipboardImageSyncToggleListener listener) {
        this.clipboardImageSyncToggleListener = listener;
    }
    public void setImagePushRequestedListener(OnImagePushRequestedListener listener) {
        this.imagePushRequestedListener = listener;
    }
    public void setNotifCommandListener(OnNotifCommandListener listener) {
        this.notifCommandListener = listener;
    }
    public void setNotifSubscriptionListener(OnNotifSubscriptionListener listener) {
        this.notifSubscriptionListener = listener;
    }
    public void setNotifConfigProvider(NotifConfigProvider provider) {
        this.notifConfigProvider = provider;
    }
    public void setL2capReadySupplier(BooleanSupplier supplier) {
        this.l2capReadySupplier = supplier;
    }
}
