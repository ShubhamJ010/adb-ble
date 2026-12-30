package in.sj010.adbble.clipboard;

import in.sj010.adbble.service.AdbBleService;

import android.app.Activity;
import android.content.Intent;
import android.net.Uri;
import android.os.Build;

import java.util.ArrayList;
import java.util.List;

final class ClipboardSyncActivityIntents {
    private final ClipboardSyncActivityHost host;
    private final ClipboardSyncActivityDelivery delivery;

    ClipboardSyncActivityIntents(ClipboardSyncActivityHost host,
                                 ClipboardSyncActivityDelivery delivery) {
        this.host = host;
        this.delivery = delivery;
    }

    @SuppressWarnings("deprecation")
    Uri extractSharedUri(Intent intent) {
        Uri stream = Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU
                ? intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri.class)
                : intent.getParcelableExtra(Intent.EXTRA_STREAM);
        if (stream == null && intent.getClipData() != null && intent.getClipData().getItemCount() > 0) {
            stream = intent.getClipData().getItemAt(0).getUri();
        }
        // Some shell/legacy senders put the file in `data` instead of EXTRA_STREAM.
        if (stream == null) stream = intent.getData();
        return delivery.isSafeContentUri(stream) ? stream : null;
    }
    @SuppressWarnings("deprecation")
    List<Uri> extractSharedUris(Intent intent) {
        List<Uri> uris = new ArrayList<>();
        ArrayList<Uri> stream = Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU
                ? intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri.class)
                : intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM);
        if (stream != null) {
            uris.addAll(stream);
        }
        if (uris.isEmpty() && intent.getClipData() != null) {
            for (int i = 0; i < intent.getClipData().getItemCount(); i++) {
                uris.add(intent.getClipData().getItemAt(i).getUri());
            }
        }
        if (uris.isEmpty()) {
            Uri single = extractSharedUri(intent);
            if (single != null) uris.add(single);
        }
        uris.removeIf(uri -> !delivery.isSafeContentUri(uri));
        return uris;
    }
    @SuppressWarnings("deprecation")
    void disableAnimations() {
        try {
            if (Build.VERSION.SDK_INT >= 34) {
                // Reflective so the source still compiles against an older android.jar.
                Activity.class.getMethod("overrideActivityTransition", int.class, int.class, int.class)
                        .invoke(host.activity, 0, 0, 0); // OVERRIDE_TRANSITION_OPEN
                Activity.class.getMethod("overrideActivityTransition", int.class, int.class, int.class)
                        .invoke(host.activity, 1, 0, 0); // OVERRIDE_TRANSITION_CLOSE
            } else {
                host.activity.overridePendingTransition(0, 0);
            }
        } catch (Throwable ignored) {
        }
    }
    void finishNow() {
        host.handler.removeCallbacksAndMessages(null);
        disableAnimations();
        host.activity.finish();
    }
    boolean hasPendingWork() {
        return host.wantPull || host.wantTile || host.pendingPushText != null || host.pendingPushImageName != null;
    }
    // --- delivery ------------------------------------------------------------

    void completePull(long pullId, String text) {
        AdbBleService service = AdbBleService.getInstance();
        if (service != null) {
            service.completeFreshClip(pullId, text);
        }
    }
}
