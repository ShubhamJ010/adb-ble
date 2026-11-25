package in.sj010.adbble.receiver;

import in.sj010.adbble.service.AdbPortService;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.util.Log;

/**
 * BroadcastReceiver that triggers forceStopAndRestart when receiving
 * in.sj010.adbble.FORCE_STOP_RESTART or in.sj010.adbble.RESTART.
 */
public class RestartReceiver extends BroadcastReceiver {
    private static final String TAG = "RestartReceiver";

    @Override
    public void onReceive(Context context, Intent intent) {
        Log.i(TAG, "Broadcast received: " + (intent != null ? intent.getAction() : "null"));
        AdbPortService.forceStopAndRestart(context);
    }
}
