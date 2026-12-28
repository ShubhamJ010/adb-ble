package in.sj010.adbble.ble;

import android.content.Context;
import android.content.SharedPreferences;

import java.util.Map;

/** Persists and applies BLE advertising settings synced over CB06 0x06. */
public final class BleAdbSettings {
    private static final String PREFS = "adbble_prefs";
    private static final String KEY_HIGH_TX_POWER = "ble_high_tx_power";
    private static final String KEY_AUTO_COPY_SHARED_IMAGE = "auto_copy_shared_image";

    private BleAdbSettings() {}

    public static boolean isHighTxPowerEnabled(Context context) {
        return prefs(context).getBoolean(KEY_HIGH_TX_POWER, false);
    }

    public static void applyMacConfig(Context context, Map<String, Object> map, BleAdbServer server) {
        if (map.get("autoCopySharedImage") instanceof Boolean) {
            prefs(context).edit()
                    .putBoolean(KEY_AUTO_COPY_SHARED_IMAGE, (Boolean) map.get("autoCopySharedImage"))
                    .apply();
        }
        if (map.get("bleHighTxPower") instanceof Boolean) {
            boolean highTxPower = (Boolean) map.get("bleHighTxPower");
            prefs(context).edit().putBoolean(KEY_HIGH_TX_POWER, highTxPower).apply();
            if (server != null) {
                server.setHighTxPower(highTxPower);
            }
        }
    }

    private static SharedPreferences prefs(Context context) {
        return context.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
    }
}
