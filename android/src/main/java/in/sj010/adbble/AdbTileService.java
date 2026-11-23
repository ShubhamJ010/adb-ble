package in.sj010.adbble;

import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.graphics.drawable.Icon;
import android.os.Build;
import android.service.quicksettings.Tile;
import android.service.quicksettings.TileService;
import android.util.Log;

/**
 * Quick Settings tile displaying live ADB wireless status and port.
 *
 * Tapping the tile immediately queries the current port, updates the tile subtitle,
 * and triggers a 5-second BLE response burst so nearby paired Macs can connect.
 */
public class AdbTileService extends TileService {
    private static final String TAG = "AdbTileService";

    /**
     * Notifies SystemUI to re-query the tile state.
     *
     * @param context Application context
     */
    public static void requestListeningState(Context context) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            try {
                TileService.requestListeningState(context, new ComponentName(context, AdbTileService.class));
            } catch (Exception ignored) {}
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
        Log.i(TAG, "Tile clicked! Refreshing port & bursting beacon...");

        AdbPortService service = AdbPortService.getInstance();
        if (service != null) {
            // Service running: refresh port immediately and burst advertise beacon
            service.refreshEndpointAsync(true);
            updateTileState();
        } else {
            // Service not running: start it with BURST action
            Intent intent = new Intent(this, AdbPortService.class);
            intent.setAction("BURST");
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startForegroundService(intent);
            } else {
                startService(intent);
            }
            updateTile(Tile.STATE_ACTIVE, "ADB", "Syncing...");
        }
    }

    private void updateTileState() {
        AdbPortService service = AdbPortService.getInstance();
        if (service == null) {
            updateTile(Tile.STATE_INACTIVE, "ADB", "OFF");
            return;
        }

        String ip = service.getCurrentIp();
        int port = service.getCurrentPort();

        if (service.isAdbWifiActive() && port > 0) {
            String lastOctet = ip;
            if (ip != null && ip.contains(".")) {
                String[] parts = ip.split("\\.");
                lastOctet = parts[parts.length - 1];
            }
            String subtitle = lastOctet + ":" + port;
            updateTile(Tile.STATE_ACTIVE, "ADB", subtitle);
        } else {
            updateTile(Tile.STATE_INACTIVE, "ADB", "OFF");
        }
    }

    private void updateTile(int state, String label, String subtitle) {
        Tile tile = getQsTile();
        if (tile == null) return;

        tile.setState(state);
        tile.setLabel(label);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            tile.setSubtitle(subtitle);
        } else {
            tile.setLabel(label + " " + subtitle);
        }
        tile.setIcon(Icon.createWithResource(this, R.drawable.ic_adb));
        tile.updateTile();
    }
}
