package in.sj010.adbble.ble;

import in.sj010.adbble.clipboard.ClipItem;
import in.sj010.adbble.clipboard.ClipboardHistory;

import android.bluetooth.BluetoothDevice;
import android.content.Context;
import android.util.Log;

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
    public static final UUID SERVICE_UUID = BleClipboardServerGattState.SERVICE_UUID;
    public static final UUID CHAR_LATEST_UUID = BleClipboardServerGattState.CHAR_LATEST_UUID;
    public static final UUID CHAR_HISTORY_UUID = BleClipboardServerGattState.CHAR_HISTORY_UUID;
    public static final UUID CHAR_WRITE_UUID = BleClipboardServerGattState.CHAR_WRITE_UUID;
    public static final UUID CHAR_CONTROL_UUID = BleClipboardServerGattState.CHAR_CONTROL_UUID;
    public static final UUID CHAR_IMAGE_UUID = BleClipboardServerGattState.CHAR_IMAGE_UUID;
    public static final UUID CHAR_NOTIF_UUID = BleClipboardServerGattState.CHAR_NOTIF_UUID;
    public static final UUID CHAR_TELEMETRY_UUID = BleClipboardServerGattState.CHAR_TELEMETRY_UUID;
    public static final UUID CLIENT_CONFIG_DESC_UUID = BleClipboardServerGattState.CLIENT_CONFIG_DESC_UUID;

    public interface OnFreshClipRequest { void onFreshClipRequested(Runnable onCacheRefreshed); }
    public interface OnAdbCommandListener { void onAdbCommand(byte[] payload); }
    public interface AuthCheck { boolean isAuthorized(); }
    public interface TelemetryProvider { byte[] getTelemetryCbor(); }
    public interface OnTelemetrySubscriptionListener { void onTelemetrySubscribed(BluetoothDevice device); }
    public interface OnImageSubscriptionListener { void onImageSubscribed(BluetoothDevice device); }
    public interface OnClipSubscriptionListener { void onClipSubscribed(BluetoothDevice device); }
    public interface OnScreenshotSyncToggleListener { void onScreenshotSyncToggled(boolean enabled); }
    public interface OnClipboardImageSyncToggleListener { void onClipboardImageSyncToggled(boolean enabled); }
    public interface OnImagePushRequestedListener { void onImagePushRequested(BluetoothDevice device); }
    public interface OnNotifCommandListener { void onNotifCommand(BluetoothDevice device, byte opcode, byte[] cborBody); }
    public interface OnNotifSubscriptionListener { void onNotifSubscriptionChanged(boolean hasSubscribers); }
    public interface NotifConfigProvider { byte[] getNotifConfigCbor(); }
    public interface OnClipReceivedListener { void onClipReceived(String text); }
    public interface OnConnectionStateListener {
        void onConnected(BluetoothDevice device);
        void onDisconnected(BluetoothDevice device);
    }

    private final BleClipboardServerGattState state;
    private final BleClipboardServerDispatch dispatch;
    private final BleClipboardServerRequests requests;
    private final BleClipboardServerWrites writes;
    private final BleClipboardServerReads reads;
    private final BleClipboardServerGattCallbacks callbacks;
    private final BleClipboardServerFrames frames;
    private final BleClipboardServerResults results;

    public BleClipboardServer(Context context, ClipboardHistory history) {
        this.state = new BleClipboardServerGattState(context, history);
        this.dispatch = new BleClipboardServerDispatch(this.state);
        this.requests = new BleClipboardServerRequests(this.state, this.dispatch);
        this.writes = new BleClipboardServerWrites(this.state, this.dispatch, this.requests);
        this.reads = new BleClipboardServerReads(this.state, this.dispatch, this.requests, this.writes);
        this.callbacks = new BleClipboardServerGattCallbacks(
                this.state, this.dispatch, this.requests, this.writes, this.reads);
        this.frames = new BleClipboardServerFrames(this.state, this.callbacks);
        this.results = new BleClipboardServerResults(this.state, this.callbacks);
    }

    public void start() { callbacks.start(); }
    public void stop() { reads.stop(); }
    public boolean hasClipSubscribers() { return callbacks.hasClipSubscribers(); }
    public boolean hasImageSubscribers() { return callbacks.hasImageSubscribers(); }
    public boolean hasNotifSubscribers() { return reads.hasNotifSubscribers(); }
    public void sendNotifFrame(byte[] frame) { frames.sendNotifFrame(frame); }
    public void notifyTelemetry(byte[] payload) { frames.notifyTelemetry(payload); }
    public void notifyAdbResult(byte status, int port, String ip) { frames.notifyAdbResult(status, port, ip); }
    public void notifyFsResult(int port, String ip) { frames.notifyFsResult(port, ip); }
    public void notifyShareAvailable(int count) { frames.notifyShareAvailable(count); }
    public void notifyInstallResult(boolean ok, String message) { results.notifyInstallResult(ok, message); }
    public void notifyImageServerReady(BluetoothDevice targetDevice, int port, int psm) {
        results.notifyImageServerReady(targetDevice, port, psm);
    }

    public void notifyNewClip(ClipItem item) {
        synchronized (state) {
            if (item == null) return;
            if (state.gattServer == null || state.charLatest == null || state.subscribedClipDevices.isEmpty()) {
                return;
            }

            byte[] payload = ClipboardHistory.encodeEnvelope(item.seq, item.lastCopiedAtMs, item.textBody);
            boolean l2capReady = state.isL2capReady();
            for (BluetoothDevice device : state.subscribedClipDevices) {
                byte[] wire = (l2capReady && payload.length > callbacks.maxAttPayloadBytes(device))
                        ? BleClipboardServerGattState.CLIP_OVERFLOW_MARKER
                        : payload;
                callbacks.notifyCharacteristic(device, state.charLatest, wire);
            }
        }
    }
    public void notifyImageAvailable(int port, int size, byte[] sha256Bytes, int psm,
                                     long seq, long lastCopiedAtMs) {
        synchronized (state) {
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
            state.lastImagePayload = payload;

            if (state.gattServer == null || state.charImage == null || state.subscribedImageDevices.isEmpty()) {
                return;
            }

            callbacks.notifySubscribers(state.subscribedImageDevices, state.charImage, payload);
            Log.i(BleClipboardServerGattState.TAG, "Notified image available (port=" + port + ", psm=" + psm + ", size=" + size
                    + ", seq=" + seq + ")");
        }
    }
    public void setClipReceivedListener(OnClipReceivedListener listener) { state.clipReceivedListener = listener; }
    public void setConnectionStateListener(OnConnectionStateListener listener) { state.connectionStateListener = listener; }
    public void setFreshClipRequestListener(OnFreshClipRequest listener) { state.freshClipRequest = listener; }
    public void setFreshClipTimeoutListener(Runnable listener) { state.freshClipTimeoutListener = listener; }
    public void setResponseExecutor(Executor executor) { state.responseExecutor = executor; }
    public void setAdbCommandListener(OnAdbCommandListener listener) { state.adbCommandListener = listener; }
    public void setAuthCheck(AuthCheck check) { state.authCheck = check; }
    public void setTelemetryProvider(TelemetryProvider provider) { state.telemetryProvider = provider; }
    public void setTelemetrySubscriptionListener(OnTelemetrySubscriptionListener listener) { state.telemetrySubscriptionListener = listener; }
    public void setImageSubscriptionListener(OnImageSubscriptionListener listener) { state.imageSubscriptionListener = listener; }
    public void setClipSubscriptionListener(OnClipSubscriptionListener listener) { state.clipSubscriptionListener = listener; }
    public void setScreenshotSyncToggleListener(OnScreenshotSyncToggleListener listener) { state.screenshotSyncToggleListener = listener; }
    public void setClipboardImageSyncToggleListener(OnClipboardImageSyncToggleListener listener) { state.clipboardImageSyncToggleListener = listener; }
    public void setImagePushRequestedListener(OnImagePushRequestedListener listener) { state.imagePushRequestedListener = listener; }
    public void setNotifCommandListener(OnNotifCommandListener listener) { state.notifCommandListener = listener; }
    public void setNotifSubscriptionListener(OnNotifSubscriptionListener listener) { state.notifSubscriptionListener = listener; }
    public void setNotifConfigProvider(NotifConfigProvider provider) { state.notifConfigProvider = provider; }
    public void setL2capReadySupplier(BooleanSupplier supplier) { state.l2capReadySupplier = supplier; }
}
