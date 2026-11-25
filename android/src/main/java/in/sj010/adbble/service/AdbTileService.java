package in.sj010.adbble.service;

import in.sj010.adbble.R;
import android.bluetooth.BluetoothAdapter;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.drawable.Icon;
import android.os.Build;
import android.service.quicksettings.Tile;
import android.service.quicksettings.TileService;
import android.util.Log;

import rikka.shizuku.Shizuku;

/**
 * Modern Quick Settings tile for ADB Wireless & Mac BLE Handover.
 *
 * Dynamic title & subtitle reflecting live ADB port, Mac state (Awake / Asleep),
 * BLE GATT link status, and Handover clipboard availability.
 */
public class AdbTileService extends TileService {
    private static final String TAG = "AdbTileService";
    private static final String DEFAULT_LABEL = "Mac";
    private static final int SHIZUKU_REQUEST_CODE = 1001;

    /**
     * Notifies SystemUI to re-query the tile state.
     */
    public static void requestListeningState(Context context) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            try {
                TileService.requestListeningState(context, new ComponentName(context, AdbTileService.class));
            } catch (Throwable t) {
                Log.w(TAG, "requestListeningState failed", t);
            }
        }
    }

    @Override
    public void onStartListening() {
        super.onStartListening();
        Log.i(TAG, "onStartListening called");
        updateTileState();
    }

    @Override
    public void onClick() {
        super.onClick();
        Log.i(TAG, "Tile clicked!");

        BluetoothAdapter bt = BluetoothAdapter.getDefaultAdapter();
        if (bt == null || !bt.isEnabled()) {
            updateTile(Tile.STATE_UNAVAILABLE, deviceLabel(), "Bluetooth off");
            Intent btIntent = new Intent(android.provider.Settings.ACTION_BLUETOOTH_SETTINGS);
            btIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                    android.app.PendingIntent pi = android.app.PendingIntent.getActivity(this, 0, btIntent, android.app.PendingIntent.FLAG_IMMUTABLE);
                    startActivityAndCollapse(pi);
                } else {
                    startActivityAndCollapse(btIntent);
                }
            } catch (Exception ignored) {}
            return;
        }

        AdbPortService service = AdbPortService.getInstance();
        if (service == null) {
            Intent intent = new Intent(this, AdbPortService.class);
            intent.setAction("BURST");
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startForegroundService(intent);
            } else {
                startService(intent);
            }
            showConnecting("Starting…");
            return;
        }

        int port = service.getCurrentPort();
        if (!service.isGattAlive()) {
            service.reinitBleStack();
        }
        if (!service.isAdbWifiActive() || port <= 0) {
            if (Shizuku.pingBinder()) {
                if (!hasShizukuPermission()) {
                    // Shizuku v11+ keeps its own per-UID grant, so it has to be asked
                    // through its dialog once; a `pm grant` of API_V23 is not enough.
                    showConnecting("Authorize Shizuku");
                    try {
                        Shizuku.requestPermission(SHIZUKU_REQUEST_CODE);
                    } catch (Throwable t) {
                        Log.w(TAG, "Shizuku permission request failed", t);
                    }
                    return;
                }
                showConnecting("Starting…");
                service.enableAdbWifiAsync(this::updateTileState);
            } else {
                showConnecting("Waking Mac");
                service.refreshEndpointAsync(true);
            }
        } else {
            // Wireless ADB is ON: burst for 5s to wake the Mac right away.
            showConnecting("Waking Mac");
            service.refreshEndpointAsync(true);
        }
    }

    /** True only when Shizuku itself has granted this app (not the legacy runtime grant). */
    private boolean hasShizukuPermission() {
        try {
            return Shizuku.checkSelfPermission() == PackageManager.PERMISSION_GRANTED;
        } catch (Throwable t) {
            Log.w(TAG, "Shizuku permission check failed", t);
            return false;
        }
    }

    private void updateTileState() {
        String label = deviceLabel();
        BluetoothAdapter bt = BluetoothAdapter.getDefaultAdapter();
        if (bt == null || !bt.isEnabled()) {
            updateTile(Tile.STATE_UNAVAILABLE, label, "Bluetooth off");
            return;
        }

        AdbPortService service = AdbPortService.getInstance();
        if (service == null) {
            updateTile(Tile.STATE_INACTIVE, label, "Tap to connect");
            return;
        }

        String ip = service.getCurrentIp();
        if (ip == null || ip.isEmpty() || "0.0.0.0".equals(ip)) {
            updateTile(Tile.STATE_UNAVAILABLE, label, "No Wi-Fi");
            return;
        }

        int port = service.getCurrentPort();
        if (!service.isAdbWifiActive() || port <= 0) {
            if (service.isBeaconBursting()) {
                updateTile(Tile.STATE_ACTIVE, label, "Waking Mac");
            } else if (service.isMacConnected()) {
                updateTile(Tile.STATE_ACTIVE, label, "Linked (BLE)");
            } else {
                updateTile(Tile.STATE_INACTIVE, label, "Tap to link Mac");
            }
            return;
        }

        if (service.isBeaconBursting()) {
            updateTile(Tile.STATE_ACTIVE, label, "Waking Mac");
        } else if (service.isMacConnected()) {
            updateTile(Tile.STATE_ACTIVE, label, "Linked · :" + port);
        } else if (service.hasMacConnectedOnce()) {
            if (service.hasStagedHandoverClip()) {
                updateTile(Tile.STATE_ACTIVE, label, "Asleep · Clip ready");
            } else {
                updateTile(Tile.STATE_INACTIVE, label, "Tap to wake Mac");
            }
        } else {
            updateTile(Tile.STATE_INACTIVE, label, "Tap to link Mac");
        }
    }

    /** Tile label: the Mac's advertised computer name, else the static fallback. */
    private String deviceLabel() {
        AdbPortService service = AdbPortService.getInstance();
        String name = service != null ? service.getMacDeviceName() : null;
        if (name == null || name.trim().isEmpty()) return DEFAULT_LABEL;
        // Quick Settings labels are short by design.
        return name.length() > 24 ? name.substring(0, 23) + "…" : name;
    }

    /** Shows the in-flight state while a tap connects or wakes the Mac. */
    private void showConnecting(String subtitle) {
        updateTile(Tile.STATE_ACTIVE, deviceLabel(), subtitle);
    }

    private void updateTile(int state, String label, String subtitle) {
        Tile tile = getQsTile();
        if (tile == null) {
            Log.w(TAG, "updateTile: getQsTile() is null");
            return;
        }

        Log.i(TAG, "updateTile: state=" + state + ", label=" + label + ", subtitle=" + subtitle);
        tile.setState(state);
        // Pre-Q has no subtitle, so the state text is folded into the label.
        tile.setLabel(Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q ? label : label + " " + subtitle);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            tile.setSubtitle(subtitle);
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            tile.setStateDescription(subtitle);
        }
        tile.setIcon(Icon.createWithResource(this, R.drawable.ic_adb));
        tile.updateTile();
    }
}
