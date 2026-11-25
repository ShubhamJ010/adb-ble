package in.sj010.adbble.ble;

import in.sj010.adbble.service.AdbTileService;

import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothManager;
import android.bluetooth.le.AdvertiseCallback;
import android.bluetooth.le.AdvertiseData;
import android.bluetooth.le.AdvertiseSettings;
import android.bluetooth.le.BluetoothLeAdvertiser;
import android.bluetooth.le.BluetoothLeScanner;
import android.bluetooth.le.ScanCallback;
import android.bluetooth.le.ScanFilter;
import android.bluetooth.le.ScanRecord;
import android.bluetooth.le.ScanResult;
import android.bluetooth.le.ScanSettings;
import android.content.Context;
import android.os.Handler;
import android.os.Looper;
import android.os.ParcelUuid;
import android.util.Log;

import java.net.InetAddress;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;

/**
 * BLE server managing wireless ADB service discovery and handshake.
 *
 * Implements two-way BLE handshake:
 * 1. Scans for Mac probe advertisement (UUID 0xADB2 / "ADB_PROBE").
 * 2. On probe reception, bursts response beacon (UUID 0xADB0) containing
 *    the current WiFi IPv4 address and wireless ADB port as 6 bytes:
 *    [IP octet 1, IP octet 2, IP octet 3, IP octet 4, Port high, Port low].
 */
public class BleAdbServer {
    private static final String TAG = "BleAdbServer";

    /** 0000ADB0-0000-1000-8000-00805F9B34FB for Response Beacon (Phone -> Mac). */
    public static final UUID SERVICE_UUID = UUID.fromString("0000ADB0-0000-1000-8000-00805F9B34FB");
    public static final ParcelUuid PARCEL_SERVICE_UUID = new ParcelUuid(SERVICE_UUID);

    /** 0000ADB2-0000-1000-8000-00805F9B34FB for Probe (Mac -> Phone). */
    public static final UUID PROBE_UUID = UUID.fromString("0000ADB2-0000-1000-8000-00805F9B34FB");
    public static final ParcelUuid PARCEL_PROBE_UUID = new ParcelUuid(PROBE_UUID);

    private final Context context;
    private final BluetoothManager bluetoothManager;
    private final BluetoothAdapter bluetoothAdapter;
    private final Handler handler = new Handler(Looper.getMainLooper());

    private BluetoothLeAdvertiser advertiser;
    private BluetoothLeScanner scanner;

    private String currentIp = "0.0.0.0";
    private int currentPort = 0;
    private boolean isAdvertising = false;
    private boolean isScanning = false;
    private Runnable stopBurstRunnable;
    private Runnable taperBurstRunnable;

    /** Callback invoked when a Mac probe BLE packet is received.
     * The Mac advertises its computer name alongside the probe UUID; it is empty
     * when the scan record carried none. */
    public interface OnProbeReceivedListener {
        void onProbeReceived(String deviceName);
    }
    private OnProbeReceivedListener probeListener;

    /**
     * Initializes the BLE server with the given application context.
     *
     * @param context Application context
     */
    public BleAdbServer(Context context) {
        this.context = context;
        this.bluetoothManager = (BluetoothManager) context.getSystemService(Context.BLUETOOTH_SERVICE);
        this.bluetoothAdapter = bluetoothManager != null ? bluetoothManager.getAdapter() : BluetoothAdapter.getDefaultAdapter();
    }

    private BluetoothAdapter getAdapter() {
        return bluetoothManager != null ? bluetoothManager.getAdapter() : BluetoothAdapter.getDefaultAdapter();
    }

    /**
     * Registers a listener for incoming Mac probe packets.
     *
     * @param listener Callback listener
     */
    public void setProbeListener(OnProbeReceivedListener listener) {
        this.probeListener = listener;
    }

    /**
     * Updates the local IP address and ADB port to advertise in response beacons.
     *
     * @param ip Device WiFi IPv4 address
     * @param port Active wireless ADB port
     */
    public synchronized void setEndpoint(String ip, int port) {
        this.currentIp = (ip != null && !ip.isEmpty()) ? ip : "0.0.0.0";
        this.currentPort = port;
        Log.i(TAG, "BleAdbServer endpoint set: " + currentIp + ":" + currentPort);
    }

    /**
     * Starts scanning for Mac probe advertisement packets (UUID 0xADB2).
     */
    public synchronized void startListeningForProbes() {
        BluetoothAdapter adapter = getAdapter();
        if (adapter == null || !adapter.isEnabled()) {
            Log.e(TAG, "Bluetooth not available");
            isScanning = false;
            return;
        }
        if (isScanning && scanner != null) return;
        isScanning = false;

        scanner = adapter.getBluetoothLeScanner();
        if (scanner == null) {
            Log.e(TAG, "BluetoothLeScanner not available, retrying in 1s");
            handler.postDelayed(this::startListeningForProbes, 1000);
            return;
        }

        List<ScanFilter> filters = new ArrayList<>();
        // Filter by 128-bit UUID
        filters.add(new ScanFilter.Builder().setServiceUuid(PARCEL_PROBE_UUID).build());
        // Filter by 16-bit UUID (0xADB2)
        filters.add(new ScanFilter.Builder().setServiceUuid(ParcelUuid.fromString("0000ADB2-0000-1000-8000-00805F9B34FB")).build());

        ScanSettings settings = new ScanSettings.Builder()
                .setScanMode(ScanSettings.SCAN_MODE_BALANCED)
                .build();

        try {
            scanner.startScan(filters, settings, scanCallback);
            isScanning = true;
            Log.i(TAG, "BLE listening for Mac probe started (Balanced with filters)");
        } catch (Throwable t) {
            Log.e(TAG, "Error starting scan", t);
        }
    }

    /**
     * Stops listening for Mac probe packets.
     */
    public synchronized void stopListeningForProbes() {
        if (scanner != null && isScanning) {
            try {
                scanner.stopScan(scanCallback);
            } catch (Exception ignored) {}
        }
        isScanning = false;
        scanner = null;
        Log.i(TAG, "BLE listening stopped");
    }

    /**
     * Broadcasts the endpoint response beacon for a specific duration in milliseconds.
     *
     * @param durationMs Duration of active advertising in milliseconds
     */
    public synchronized void burstAdvertise(long durationMs) {
        BluetoothAdapter adapter = getAdapter();
        if (adapter == null || !adapter.isEnabled()) return;
        // In Basic mode, port can be 0 (no ADB yet), but we still burst advertise
        // so Mac discovers the phone and establishes the BLE GATT connection.

        advertiser = adapter.getBluetoothLeAdvertiser();
        if (advertiser == null) {
            Log.e(TAG, "BluetoothLeAdvertiser not supported");
            return;
        }

        if (stopBurstRunnable != null) {
            handler.removeCallbacks(stopBurstRunnable);
        }
        if (taperBurstRunnable != null) {
            handler.removeCallbacks(taperBurstRunnable);
            taperBurstRunnable = null;
        }

        startAdvertiseWithSettings(AdvertiseSettings.ADVERTISE_MODE_LOW_LATENCY, AdvertiseSettings.ADVERTISE_TX_POWER_HIGH);
        Log.i(TAG, "BLE burst advertising started for " + currentIp + ":" + currentPort + " (" + durationMs + "ms)");

        if (durationMs > 1500) {
            taperBurstRunnable = () -> {
                if (!isAdvertising) return;
                startAdvertiseWithSettings(AdvertiseSettings.ADVERTISE_MODE_BALANCED, AdvertiseSettings.ADVERTISE_TX_POWER_HIGH);
            };
            handler.postDelayed(taperBurstRunnable, 1500);
        }

        stopBurstRunnable = () -> {
            stopAdvertising();
            if (context != null) {
                AdbTileService.requestListeningState(context);
            }
        };
        handler.postDelayed(stopBurstRunnable, durationMs);
    }

    private void startAdvertiseWithSettings(int mode, int txPower) {
        if (advertiser == null) return;
        if (isAdvertising) {
            try {
                advertiser.stopAdvertising(advertiseCallback);
            } catch (Exception ignored) {}
            isAdvertising = false;
        }

        AdvertiseSettings settings = new AdvertiseSettings.Builder()
                .setAdvertiseMode(mode)
                .setTxPowerLevel(txPower)
                .setConnectable(true)
                .setTimeout(0)
                .build();

        byte[] payload = buildPayload(currentIp, currentPort);

        AdvertiseData data = new AdvertiseData.Builder()
                .setIncludeDeviceName(false)
                .setIncludeTxPowerLevel(false)
                .addServiceUuid(PARCEL_SERVICE_UUID)
                .addServiceData(PARCEL_SERVICE_UUID, payload)
                .build();

        AdvertiseData scanResponse = new AdvertiseData.Builder()
                .setIncludeDeviceName(true)
                .build();

        try {
            advertiser.startAdvertising(settings, data, scanResponse, advertiseCallback);
            isAdvertising = true;
        } catch (Throwable t) {
            Log.e(TAG, "Error starting burst advertising", t);
        }
    }

    public synchronized boolean isAdvertising() {
        return isAdvertising;
    }

    /**
     * Immediately stops active BLE advertisement.
     */
    public synchronized void stopAdvertising() {
        if (stopBurstRunnable != null) {
            handler.removeCallbacks(stopBurstRunnable);
            stopBurstRunnable = null;
        }
        if (taperBurstRunnable != null) {
            handler.removeCallbacks(taperBurstRunnable);
            taperBurstRunnable = null;
        }
        if (advertiser != null && isAdvertising) {
            try {
                advertiser.stopAdvertising(advertiseCallback);
            } catch (Exception ignored) {}
        }
        isAdvertising = false;
        advertiser = null;
        Log.i(TAG, "BLE burst advertising stopped");
    }

    /**
     * Stops both probe scanning and response advertising.
     */
    public synchronized void stopAll() {
        stopListeningForProbes();
        stopAdvertising();
    }

    private final ScanCallback scanCallback = new ScanCallback() {
        @Override
        public void onScanResult(int callbackType, ScanResult result) {
            String name = advertisedName(result);
            Log.i(TAG, "PROBE DETECTED FROM MAC: " + name);
            if (probeListener != null) {
                probeListener.onProbeReceived(name);
            } else {
                burstAdvertise(5000);
            }
        }

        @Override
        public void onScanFailed(int errorCode) {
            Log.e(TAG, "Scan failed with error: " + errorCode);
            isScanning = false;
        }
    };

    private final AdvertiseCallback advertiseCallback = new AdvertiseCallback() {
        @Override
        public void onStartSuccess(AdvertiseSettings settingsInEffect) {
            Log.i(TAG, "Burst advertisement active");
        }

        @Override
        public void onStartFailure(int errorCode) {
            Log.e(TAG, "Burst advertisement failed code: " + errorCode);
            isAdvertising = false;
        }
    };

    /** The Mac's advertised computer name, or "" when the scan record has none. */
    private static String advertisedName(ScanResult result) {
        ScanRecord record = result.getScanRecord();
        String name = record != null ? record.getDeviceName() : null;
        if ((name == null || name.trim().isEmpty()) && result.getDevice() != null) {
            try {
                name = result.getDevice().getName();
            } catch (SecurityException ignored) {
            }
        }
        return name != null ? name.trim() : "";
    }

    /**
     * Serializes an IPv4 address and port into a 6-byte payload.
     * Bytes 0-3: 4-byte IPv4 address.
     * Bytes 4-5: 16-bit big-endian port number.
     *
     * @param ip IPv4 address string (e.g. "192.168.1.50")
     * @param port TCP port number
     * @return 6-byte packed payload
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
