package in.sj010.adbble.receiver;

import in.sj010.adbble.service.AdbBleService;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.os.Build;
import android.util.Log;

/**
 * Headless boot receiver: auto-starts {@link AdbBleService} on device startup
 * or package upgrade. Zero UI or manual tap required on phone.
 */
public class BootReceiver extends BroadcastReceiver {
    private static final String TAG = "BootReceiver";

    @Override
    public void onReceive(Context context, Intent intent) {
        if (intent == null) return;
        String action = intent.getAction();
        Log.i(TAG, "onReceive action: " + action);

        if (Intent.ACTION_BOOT_COMPLETED.equals(action)
                || Intent.ACTION_LOCKED_BOOT_COMPLETED.equals(action)
                || Intent.ACTION_MY_PACKAGE_REPLACED.equals(action)) {
            Intent serviceIntent = new Intent(context, AdbBleService.class);
            if (Intent.ACTION_MY_PACKAGE_REPLACED.equals(action)) {
                serviceIntent.putExtra(AdbBleService.EXTRA_FAST_ADVERTISE, true);
            }
            try {
                context.startForegroundService(serviceIntent);
                Log.i(TAG, "Started AdbBleService on boot/package replace");
            } catch (Throwable t) {
                Log.e(TAG, "Failed to start AdbBleService from BootReceiver", t);
            }
        }
    }
}
