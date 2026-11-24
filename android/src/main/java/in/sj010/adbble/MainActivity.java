package in.sj010.adbble;

import android.app.Activity;
import android.content.Intent;
import android.os.Build;
import android.os.Bundle;

/**
 * Bootstrap activity that launches {@link AdbPortService}.
 * Automatically finishes itself immediately after starting the foreground service.
 */
public class MainActivity extends Activity {
    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        if (getIntent() != null && getIntent().getBooleanExtra("restart", false)) {
            AdbPortService.forceStopAndRestart(this);
            finish();
            return;
        }
        startAdbService();
        finish();
    }

    @Override
    protected void onResume() {
        super.onResume();
        if (!isFinishing()) {
            finish();
        }
    }

    private void startAdbService() {
        Intent intent = new Intent(this, AdbPortService.class);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            startForegroundService(intent);
        } else {
            startService(intent);
        }
    }
}
