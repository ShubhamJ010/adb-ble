package in.sj010.adbble.notify;

import in.sj010.adbble.provider.ClipFileProvider;

import android.app.Activity;
import android.content.Intent;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.util.Log;

/**
 * Unexported Activity that launches handover notification actions from an
 * explicit {@link android.app.PendingIntent}. Avoids handing implicit
 * PendingIntents to the system notification manager.
 */
public final class HandoverOpenActivity extends Activity {
    private static final String TAG = "AdbBleHandover";
    static final String EXTRA_TARGET_INTENT = "target_intent";

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        try {
            Intent target = readTargetIntent(getIntent());
            if (target != null && isAllowedTarget(target)) {
                target.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                startActivity(target);
            }
        } catch (Throwable t) {
            Log.w(TAG, "Failed to open handover target", t);
        } finally {
            finish();
        }
    }

    private static Intent readTargetIntent(Intent wrapper) {
        if (wrapper == null) return null;
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            return wrapper.getParcelableExtra(EXTRA_TARGET_INTENT, Intent.class);
        }
        return wrapper.getParcelableExtra(EXTRA_TARGET_INTENT);
    }

    private boolean isAllowedTarget(Intent target) {
        String action = target.getAction();
        if (Intent.ACTION_CHOOSER.equals(action)) {
            return true;
        }
        if (target.getComponent() != null
                && getPackageName().equals(target.getComponent().getPackageName())) {
            return true;
        }
        Uri data = target.getData();
        if (Intent.ACTION_VIEW.equals(action) && data != null) {
            String scheme = data.getScheme();
            if ("http".equalsIgnoreCase(scheme) || "https".equalsIgnoreCase(scheme)) {
                return true;
            }
            return "content".equalsIgnoreCase(scheme)
                    && ClipFileProvider.AUTHORITY.equals(data.getAuthority());
        }
        return Intent.ACTION_MAIN.equals(action)
                && target.hasCategory(Intent.CATEGORY_LAUNCHER)
                && target.getComponent() != null;
    }
}
