package in.sj010.adbble.ble;

import in.sj010.adbble.service.AdbTileService;

import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothManager;
import android.bluetooth.le.AdvertiseCallback;
import android.bluetooth.le.AdvertiseData;
import android.bluetooth.le.AdvertiseSettings;
import android.bluetooth.le.BluetoothLeAdvertiser;
import android.content.Context;
import android.os.Handler;
import android.os.Looper;
import android.os.ParcelUuid;
import android.util.Log;

import java.net.InetAddress;
import java.util.UUID;

/**
 * BLE beacon server for Mac discovery.
 *
 * Advertises connectable UUID 0xADB0 using low-power TX when disconnected so the
 * Mac central can initiate GATT directly without the phone running a BLE scan.
 * Stops advertising once GATT is connected, and supports brief high-TX bursts
 * when triggered manually (e.g. Quick Settings tile).
 */
public class BleAdbServer {
    private static final String TAG = "BleAdbServer";

    /** 0000ADB0-0000-1000-8000-00805F9B34FB for Beacon (Phone -> Mac). */
    public static final UUID SERVICE_UUID = UUID.fromString("0000ADB0-0000-1000-8000-00805F9B34FB");
    public static final ParcelUuid PARCEL_SERVICE_UUID = new ParcelUuid(SERVICE_UUID);
    private static final byte[] EMPTY_ENDPOINT_PAYLOAD = new byte[6];

    private final Context context;
    private final BluetoothManager bluetoothManager;
    private final Handler handler = new Handler(Looper.getMainLooper());

    private BluetoothLeAdvertiser advertiser;

    private String currentIp = "0.0.0.0";
    private int currentPort = 0;
    private boolean isAdvertising = false;
    private boolean isBursting = false;
    private boolean passiveWanted = false;
    private Runnable stopBurstRunnable;
    private Runnable taperBurstRunnable;

    public BleAdbServer(Context context) {
        this.context = context;
        this.bluetoothManager = (BluetoothManager) context.getSystemService(Context.BLUETOOTH_SERVICE);
    }

    private BluetoothAdapter getAdapter() {
        return bluetoothManager != null ? bluetoothManager.getAdapter() : BluetoothAdapter.getDefaultAdapter();
    }

    /**
     * Updates the local IP address and ADB port advertised during manual bursts.
     */
    public synchronized void setEndpoint(String ip, int port) {
        this.currentIp = (ip != null && !ip.isEmpty()) ? ip : "0.0.0.0";
        this.currentPort = port;
        Log.i(TAG, "BleAdbServer endpoint set: " + currentIp + ":" + currentPort);
    }

    /**
     * Starts low-power connectable 0xADB0 beacon advertising while disconnected.
     * Payload stays zeroed (0.0.0.0:0) so Wi-Fi IP is never broadcast over BLE air;
     * real IP/port is read over GATT CB04 after Mac connects.
     */
    public synchronized void startPassiveBeacon() {
        passiveWanted = true;
        if (isBursting) {
            return;
        }
        if (isAdvertising && advertiser != null) {
            return;
        }
        BluetoothAdapter adapter = getAdapter();
        if (adapter == null || !adapter.isEnabled()) {
            Log.e(TAG, "Bluetooth not available");
            isAdvertising = false;
            return;
        }
        advertiser = adapter.getBluetoothLeAdvertiser();
        if (advertiser == null) {
            Log.e(TAG, "BluetoothLeAdvertiser not supported");
            return;
        }
        startAdvertiseWithSettings(
                AdvertiseSettings.ADVERTISE_MODE_LOW_POWER,
                AdvertiseSettings.ADVERTISE_TX_POWER_MEDIUM,
                EMPTY_ENDPOINT_PAYLOAD
        );
        Log.i(TAG, "BLE passive 0xADB0 beacon started (Low Power)");
    }

    /**
     * Broadcasts an elevated-rate beacon burst for durationMs, then falls back to
     * passive low-power advertising if still wanted, or stops.
     */
    public synchronized void burstAdvertise(long durationMs) {
        BluetoothAdapter adapter = getAdapter();
        if (adapter == null || !adapter.isEnabled()) return;

        advertiser = adapter.getBluetoothLeAdvertiser();
        if (advertiser == null) {
            Log.e(TAG, "BluetoothLeAdvertiser not supported");
            return;
        }

        cancelBurstRunnables();
        isBursting = true;
        byte[] payload = buildPayload(currentIp, currentPort);
        startAdvertiseWithSettings(
                AdvertiseSettings.ADVERTISE_MODE_LOW_LATENCY,
                AdvertiseSettings.ADVERTISE_TX_POWER_HIGH,
                payload
        );
        Log.i(TAG, "BLE burst advertising started for " + currentIp + ":" + currentPort + " (" + durationMs + "ms)");

        if (durationMs > 1500) {
            taperBurstRunnable = () -> {
                synchronized (BleAdbServer.this) {
                    if (!isBursting) return;
                    startAdvertiseWithSettings(
                            AdvertiseSettings.ADVERTISE_MODE_BALANCED,
                            AdvertiseSettings.ADVERTISE_TX_POWER_HIGH,
                            buildPayload(currentIp, currentPort)
                    );
                }
            };
            handler.postDelayed(taperBurstRunnable, 1500);
        }

        stopBurstRunnable = () -> {
            synchronized (BleAdbServer.this) {
                isBursting = false;
                taperBurstRunnable = null;
                stopBurstRunnable = null;
                if (passiveWanted) {
                    stopAdvertiserLocked();
                    startPassiveBeacon();
                } else {
                    stopAdvertising();
                }
            }
            if (context != null) {
                AdbTileService.requestListeningState(context);
            }
        };
        handler.postDelayed(stopBurstRunnable, durationMs);
    }

    private void cancelBurstRunnables() {
        if (stopBurstRunnable != null) {
            handler.removeCallbacks(stopBurstRunnable);
            stopBurstRunnable = null;
        }
        if (taperBurstRunnable != null) {
            handler.removeCallbacks(taperBurstRunnable);
            taperBurstRunnable = null;
        }
    }

    private void stopAdvertiserLocked() {
        if (advertiser != null && isAdvertising) {
            try {
                advertiser.stopAdvertising(advertiseCallback);
            } catch (Exception ignored) {}
        }
        isAdvertising = false;
    }

    private void startAdvertiseWithSettings(int mode, int txPower, byte[] payload) {
        if (advertiser == null) return;
        stopAdvertiserLocked();

        AdvertiseSettings settings = new AdvertiseSettings.Builder()
                .setAdvertiseMode(mode)
                .setTxPowerLevel(txPower)
                .setConnectable(true)
                .setTimeout(0)
                .build();

        AdvertiseData data = buildAdvertiseData(payload);
        AdvertiseData scanResponse = buildScanResponse();

        try {
            advertiser.startAdvertising(settings, data, scanResponse, advertiseCallback);
            isAdvertising = true;
        } catch (Throwable t) {
            Log.e(TAG, "Error starting BLE advertising", t);
            isAdvertising = false;
            isBursting = false;
        }
    }

    private static AdvertiseData buildAdvertiseData(byte[] payload) {
        return new AdvertiseData.Builder()
                .setIncludeDeviceName(false)
                .setIncludeTxPowerLevel(false)
                .addServiceUuid(PARCEL_SERVICE_UUID)
                .addServiceData(PARCEL_SERVICE_UUID, payload)
                .build();
    }

    private static AdvertiseData buildScanResponse() {
        return new AdvertiseData.Builder()
                .setIncludeDeviceName(true)
                .build();
    }

    public synchronized boolean isAdvertising() {
        return isAdvertising;
    }

    public synchronized boolean isBursting() {
        return isBursting;
    }

    /**
     * Immediately stops all BLE advertising (called when GATT connects or BT turns off).
     */
    public synchronized void stopAdvertising() {
        passiveWanted = false;
        isBursting = false;
        cancelBurstRunnables();
        stopAdvertiserLocked();
        advertiser = null;
        Log.i(TAG, "BLE advertising stopped");
    }

    public synchronized void stopAll() {
        stopAdvertising();
    }

    private final AdvertiseCallback advertiseCallback = new AdvertiseCallback() {
        @Override
        public void onStartSuccess(AdvertiseSettings settingsInEffect) {
            Log.i(TAG, "BLE advertisement active");
        }

        @Override
        public void onStartFailure(int errorCode) {
            Log.e(TAG, "BLE advertisement failed code: " + errorCode);
            synchronized (BleAdbServer.this) {
                isAdvertising = false;
                isBursting = false;
            }
        }
    };

    /**
     * Serializes an IPv4 address and port into a 6-byte payload:
     * [IPv4 (4B)][Port high (1B)][Port low (1B)].
     */
    public static byte[] buildPayload(String ip, int port) {
        byte[] payload = new byte[6];
        try {
            InetAddress addr = InetAddress.getByName(ip);
            byte[] ipBytes = addr.getAddress();
            if (ipBytes.length == 4) {
                System.arraycopy(ipBytes, 0, payload, 0, 4);
            }
        } catch (Exception e) {
            Log.w(TAG, "Failed to parse IP: " + ip);
        }
        payload[4] = (byte) ((port >> 8) & 0xFF);
        payload[5] = (byte) (port & 0xFF);
        return payload;
    }
}
