package in.sj010.adbble.service;

import in.sj010.adbble.R;
import in.sj010.adbble.clipboard.ClipboardSyncActivity;

import android.app.PendingIntent;
import android.bluetooth.BluetoothAdapter;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.graphics.drawable.Icon;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.provider.Settings;
import android.service.quicksettings.Tile;
import android.service.quicksettings.TileService;
import android.util.Log;
import android.widget.Toast;

/**
 * Quick Settings tile: a glanceable on/off mirror of the Mac connection.
 *
 * Label is the Mac computer name when known, otherwise "Mac". The tile is
 * display-only: it never starts a BLE wake burst, never starts ADB, and never
 * shows the ADB port. Tap refreshes and confirms state, and is the only
 * recovery tap when the background job is not running.
 */
public class AdbTileService extends TileService {
    private static final String TAG = "AdbTileService";
    private static final String FALLBACK_LABEL = "Mac";
    private static final long START_TIMEOUT_MS = 3000L;

    private final Handler handler = new Handler(Looper.getMainLooper());
    private final Runnable startTimeout = this::updateTileState;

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
        handler.removeCallbacks(startTimeout);
        updateTileState();
    }

    @Override
    public void onDestroy() {
        handler.removeCallbacks(startTimeout);
        super.onDestroy();
    }

    @Override
    public void onClick() {
        super.onClick();

        BluetoothAdapter bt = BluetoothAdapter.getDefaultAdapter();
        if (bt == null || !bt.isEnabled()) {
            updateTile(Tile.STATE_UNAVAILABLE, linkLabel(), "Bluetooth off", false);
            openBluetoothSettings();
            return;
        }

        AdbPortService service = AdbPortService.getInstance();
        if (service == null) {
            Intent intent = new Intent(this, AdbPortService.class);
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startForegroundService(intent);
            } else {
                startService(intent);
            }
            updateTile(Tile.STATE_INACTIVE, linkLabel(), "Starting…", false);
            handler.removeCallbacks(startTimeout);
            handler.postDelayed(startTimeout, START_TIMEOUT_MS);
            return;
        }

        updateTileState();
        // Connected sends right away; disconnected caches it in history for reconnect.
        syncClipboardNow();
    }

    /** Opens the shared focus reader; the copy lands on the Mac in one tap. */
    private void syncClipboardNow() {
        Intent intent = new Intent(this, ClipboardSyncActivity.class)
                .putExtra(ClipboardSyncActivity.EXTRA_SOURCE, ClipboardSyncActivity.SOURCE_TILE)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_NO_ANIMATION);
        launchFromTile(intent, 201);
    }

    private void openBluetoothSettings() {
        Intent btIntent = new Intent(Settings.ACTION_BLUETOOTH_SETTINGS)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        launchFromTile(btIntent, 0);
    }

    private void launchFromTile(Intent intent, int requestCode) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                PendingIntent pi = PendingIntent.getActivity(
                        this, requestCode, intent,
                        PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
                startActivityAndCollapse(pi);
            } else {
                startActivityAndCollapse(intent);
            }
        } catch (Throwable t) {
            Log.w(TAG, "Failed launching activity from tile", t);
        }
    }

    private void updateTileState() {
        BluetoothAdapter bt = BluetoothAdapter.getDefaultAdapter();
        if (bt == null || !bt.isEnabled()) {
            updateTile(Tile.STATE_UNAVAILABLE, linkLabel(), "Bluetooth off", false);
            return;
        }

        AdbPortService service = AdbPortService.getInstance();
        if (service == null) {
            updateTile(Tile.STATE_INACTIVE, linkLabel(), "Tap to start", false);
            return;
        }

        String status = statusText(service);
        boolean connected = service.isMacConnected();
        updateTile(connected ? Tile.STATE_ACTIVE : Tile.STATE_INACTIVE,
                linkLabel(service), status, service.isAdbConnected());
    }

    private String linkLabel() {
        return linkLabel(AdbPortService.getInstance());
    }

    private String linkLabel(AdbPortService service) {
        String name = service != null ? service.getMacDeviceName() : null;
        if (name == null || name.trim().isEmpty()) return FALLBACK_LABEL;
        String trimmed = name.trim();
        return trimmed.length() > 20 ? trimmed.substring(0, 19) + "…" : trimmed;
    }

    private String statusText(AdbPortService service) {
        if (service.isAdbConnected()) return "Connected · ADB";
        if (service.isMacConnected()) return "Connected";
        return "Not connected";
    }

    private void updateTile(int state, String label, String subtitle, boolean adbIcon) {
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
        tile.setIcon(Icon.createWithResource(this, adbIcon ? R.drawable.ic_adb : R.drawable.ic_ble_only));
        tile.updateTile();
        Log.d(TAG, "tile updated: label=" + label + " state=" + state + " sub=" + subtitle + " adb=" + adbIcon);
    }
}
