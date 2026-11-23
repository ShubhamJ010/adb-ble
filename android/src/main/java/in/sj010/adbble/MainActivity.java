package in.sj010.adbble;

import android.app.Activity;
import android.content.Intent;
import android.os.Build;
import android.os.Bundle;
import android.os.IBinder;
import android.util.Log;
import rikka.shizuku.Shizuku;

/**
 * Bootstrap activity that binds to Shizuku and launches {@link AdbPortService}.
 * Automatically finishes itself immediately after starting the foreground service.
 */
public class MainActivity extends Activity {
    private static final String TAG = "AdbMainActivity";

    private final Shizuku.OnBinderReceivedListener binderReceivedListener = () -> {
        Log.i(TAG, "Shizuku binder received!");
        startAdbService();
        finish();
    };

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);

        Shizuku.addBinderReceivedListenerSticky(binderReceivedListener);
        if (Shizuku.pingBinder()) {
            startAdbService();
            finish();
            return;
        }

        try {
            IBinder binder = Shizuku.getBinder();
            if (binder != null) {
                startAdbService();
                finish();
                return;
            }
        } catch (Throwable ignored) {}
    }

    private void startAdbService() {
        Intent intent = new Intent(this, AdbPortService.class);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            startForegroundService(intent);
        } else {
            startService(intent);
        }
    }

    @Override
    protected void onDestroy() {
        Shizuku.removeBinderReceivedListener(binderReceivedListener);
        super.onDestroy();
    }
}
