package in.sj010.adbble.service;

import in.sj010.adbble.R;

import android.bluetooth.BluetoothAdapter;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.graphics.drawable.Icon;
import android.os.Build;
import android.provider.Settings;
import android.service.quicksettings.Tile;
import android.service.quicksettings.TileService;
import android.util.Log;

/**
 * Quick Settings tile for Mac BLE link + ADB connection feedback/preview.
 * ADB port resolution and notifications live separately in AdbPortService and AdbPortNotifications.
 */
public class AdbTileService extends TileService {
    private static final String TAG = "AdbTileService";
    private static final String DEFAULT_LABEL = "Mac";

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
        updateTileState();
    }

    @Override
    public void onClick() {
        super.onClick();

        BluetoothAdapter bt = BluetoothAdapter.getDefaultAdapter();
        if (bt == null || !bt.isEnabled()) {
            updateTile(Tile.STATE_UNAVAILABLE, deviceLabel(), "Bluetooth off");
            openBluetoothSettings();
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
            updateTile(Tile.STATE_ACTIVE, deviceLabel(), "Starting…");
            return;
        }

        if (!service.isGattAlive()) {
            service.reinitBleStack();
        }
        if (!service.isMacConnected()) {
            updateTile(Tile.STATE_ACTIVE, deviceLabel(), "Waking Mac");
            service.burstBeaconNow();
            service.refreshEndpointAsync(false, true);
        } else {
            updateTileState();
        }
    }

    private void openBluetoothSettings() {
        Intent btIntent = new Intent(Settings.ACTION_BLUETOOTH_SETTINGS);
        btIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                android.app.PendingIntent pi = android.app.PendingIntent.getActivity(
                        this, 0, btIntent, android.app.PendingIntent.FLAG_IMMUTABLE);
                startActivityAndCollapse(pi);
            } else {
                startActivityAndCollapse(btIntent);
            }
        } catch (Exception ignored) {}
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
            updateTile(Tile.STATE_INACTIVE, label, "Tap to start");
            return;
        }

        int port = service.getCurrentPort();
        boolean adbListening = service.isAdbWifiActive() && port > 0;
        boolean adbConnected = service.isAdbConnected();

        if (adbConnected) {
            updateTile(Tile.STATE_ACTIVE, label, "ADB connected · :" + port, true);
            return;
        }

        if (service.isMacConnected()) {
            String sub = adbListening ? "BLE · ADB :" + port : "BLE connected";
            updateTile(Tile.STATE_ACTIVE, label, sub);
            return;
        }

        if (service.isBeaconBursting()) {
            updateTile(Tile.STATE_ACTIVE, label, "Waking Mac");
        } else if (adbListening) {
            updateTile(Tile.STATE_INACTIVE, label, "ADB ready · :" + port);
        } else if (service.hasMacConnectedOnce() && service.hasStagedHandoverClip()) {
            updateTile(Tile.STATE_ACTIVE, label, "Asleep · Clip ready");
        } else {
            updateTile(Tile.STATE_INACTIVE, label, "Tap to link Mac");
        }
    }

    private String deviceLabel() {
        AdbPortService service = AdbPortService.getInstance();
        String name = service != null ? service.getMacDeviceName() : null;
        if (name == null || name.trim().isEmpty()) return DEFAULT_LABEL;
        return name.length() > 24 ? name.substring(0, 23) + "…" : name;
    }

    private void updateTile(int state, String label, String subtitle) {
        updateTile(state, label, subtitle, false);
    }

    private void updateTile(int state, String label, String subtitle, boolean adbConnected) {
        Tile tile = getQsTile();
        if (tile == null) return;

        tile.setState(state);
        tile.setLabel(Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q ? label : label + " " + subtitle);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            tile.setSubtitle(subtitle);
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            tile.setStateDescription(subtitle);
        }
        tile.setIcon(Icon.createWithResource(this, adbConnected ? R.drawable.ic_adb : R.drawable.ic_ble_only));
        tile.updateTile();
        Log.d(TAG, "tile updated: state=" + state + " sub=" + subtitle + " adb=" + adbConnected);
    }
}
