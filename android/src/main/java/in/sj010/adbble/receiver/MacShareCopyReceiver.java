package in.sj010.adbble.receiver;

import android.content.BroadcastReceiver;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
import android.content.Intent;
import android.widget.Toast;

/** Copies a Mac Share host/password extra to the clipboard (notification actions). */
public final class MacShareCopyReceiver extends BroadcastReceiver {
    public static final String ACTION_COPY = "in.sj010.adbble.COPY_MAC_SHARE";
    public static final String EXTRA_VALUE = "value";
    public static final String EXTRA_LABEL = "label";

    @Override
    public void onReceive(Context context, Intent intent) {
        String value = intent.getStringExtra(EXTRA_VALUE);
        if (value == null || value.isEmpty()) return;
        ClipboardManager clipboard =
                (ClipboardManager) context.getSystemService(Context.CLIPBOARD_SERVICE);
        if (clipboard != null) {
            clipboard.setPrimaryClip(ClipData.newPlainText("AdbBle Mac Share", value));
        }
        String label = intent.getStringExtra(EXTRA_LABEL);
        Toast.makeText(context, (label != null ? label : "Copied"), Toast.LENGTH_SHORT).show();
    }
}
