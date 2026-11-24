package in.sj010.adbble;

import android.bluetooth.BluetoothAdapter;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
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
    private static final String DEFAULT_LABEL = "Mac Link";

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
            updateTile(Tile.STATE_UNAVAILABLE, DEFAULT_LABEL, "Bluetooth off");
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
            updateTile(Tile.STATE_ACTIVE, "Connecting…", "Starting…");
            return;
        }

        int port = service.getCurrentPort();
        if (!service.isGattAlive()) {
            service.reinitBleStack();
        }
        if (!service.isAdbWifiActive() || port <= 0) {
            // Wireless ADB is OFF -> Turn ON via Shizuku & burst advertising
            updateTile(Tile.STATE_ACTIVE, "Connecting…", "Starting…");
            service.enableAdbWifiAsync(this::updateTileState);
        } else {
            // Wireless ADB is ON:
            // Tapping bursts BLE advertisement for 5s & refreshes endpoint to wake/connect Mac immediately
            updateTile(Tile.STATE_ACTIVE, "Connecting…", "Waking Mac");
            service.refreshEndpointAsync(true);
        }
    }

    private void updateTileState() {
        BluetoothAdapter bt = BluetoothAdapter.getDefaultAdapter();
        if (bt == null || !bt.isEnabled()) {
            updateTile(Tile.STATE_UNAVAILABLE, DEFAULT_LABEL, "Bluetooth off");
            return;
        }

        AdbPortService service = AdbPortService.getInstance();
        if (service == null) {
            updateTile(Tile.STATE_INACTIVE, DEFAULT_LABEL, "Tap to connect");
            return;
        }

        String ip = service.getCurrentIp();
        if (ip == null || "0.0.0.0".equals(ip) || ip.isEmpty()) {
            updateTile(Tile.STATE_UNAVAILABLE, DEFAULT_LABEL, "No Wi-Fi");
            return;
        }

        int port = service.getCurrentPort();
        boolean adbOn = service.isAdbWifiActive() && port > 0;

        if (!adbOn) {
            if (!Shizuku.pingBinder()) {
                updateTile(Tile.STATE_UNAVAILABLE, DEFAULT_LABEL, "Shizuku dead");
            } else {
                updateTile(Tile.STATE_INACTIVE, DEFAULT_LABEL, "Tap to connect");
            }
            return;
        }

        // Active state formatting
        if (service.isBeaconBursting()) {
            updateTile(Tile.STATE_ACTIVE, "Connecting…", "Waking Mac");
        } else if (service.isMacConnected()) {
            updateTile(Tile.STATE_ACTIVE, "Mac Connected", ":" + port + " · Linked");
        } else if (service.hasMacConnectedOnce()) {
            if (service.hasStagedHandoverClip()) {
                updateTile(Tile.STATE_ACTIVE, "Mac Asleep", "Clip ready");
            } else {
                updateTile(Tile.STATE_INACTIVE, "Mac Standby", "Tap to wake");
            }
        } else {
            updateTile(Tile.STATE_INACTIVE, DEFAULT_LABEL, "Tap to wake Mac");
        }
    }

    private void updateTile(int state, String label, String subtitle) {
        Tile tile = getQsTile();
        if (tile == null) {
            Log.w(TAG, "updateTile: getQsTile() is null");
            return;
        }

        Log.i(TAG, "updateTile: state=" + state + ", label=" + label + ", subtitle=" + subtitle);
        tile.setState(state);
        tile.setLabel(label);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            tile.setSubtitle(subtitle);
        } else {
            tile.setLabel(label + " " + subtitle);
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            tile.setStateDescription(subtitle);
        }
        tile.setIcon(Icon.createWithResource(this, R.drawable.ic_adb));
        tile.updateTile();
    }
}
