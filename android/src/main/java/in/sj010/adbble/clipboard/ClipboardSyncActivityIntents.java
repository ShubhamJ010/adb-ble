package in.sj010.adbble.clipboard;

import in.sj010.adbble.provider.ClipFileProvider;
import in.sj010.adbble.service.AdbBleService;
import in.sj010.adbble.transfer.ClipImageServer;
import in.sj010.adbble.transfer.ShareStore;

import android.app.Activity;
import android.content.ClipData;
import android.content.ClipDescription;
import android.content.ClipboardManager;
import android.content.ContentResolver;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.pm.ProviderInfo;
import android.graphics.BitmapFactory;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Environment;
import android.os.Handler;
import android.os.Looper;
import android.os.Process;
import android.util.Log;
import android.widget.Toast;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.InputStream;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;

/**
 * The non-privileged way to read the Android clipboard: get window focus, read,
 * finish. Android 10+ only serves the clipboard to a focused app, so this
 * transparent activity is the Tier 2 reader behind the Mac pull.
 *
 * It is also the single landing spot for the manual doors — the Quick Settings
 * tile and the system share sheet — because both are the same read/send path
 * with a different way in.
 *
 * The same focus window writes the other direction: a Mac clip that Shizuku
 * could not apply lands here and is written by the focused window instead.
 */
abstract class ClipboardSyncActivityIntents extends ClipboardSyncActivityDelivery {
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
        return isSafeContentUri(stream) ? stream : null;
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
        uris.removeIf(uri -> !isSafeContentUri(uri));
        return uris;
    }
    @SuppressWarnings("deprecation")
    void disableAnimations() {
        try {
            if (Build.VERSION.SDK_INT >= 34) {
                // Reflective so the source still compiles against an older android.jar.
                Activity.class.getMethod("overrideActivityTransition", int.class, int.class, int.class)
                        .invoke(this, 0, 0, 0); // OVERRIDE_TRANSITION_OPEN
                Activity.class.getMethod("overrideActivityTransition", int.class, int.class, int.class)
                        .invoke(this, 1, 0, 0); // OVERRIDE_TRANSITION_CLOSE
            } else {
                overridePendingTransition(0, 0);
            }
        } catch (Throwable ignored) {
        }
    }
    void finishNow() {
        handler.removeCallbacksAndMessages(null);
        disableAnimations();
        finish();
    }
    boolean hasPendingWork() {
        return wantPull || wantTile || pendingPushText != null || pendingPushImageName != null;
    }
    // --- delivery ------------------------------------------------------------

    void completePull(long pullId, String text) {
        AdbBleService service = AdbBleService.getInstance();
        if (service != null) {
            service.completeFreshClip(pullId, text);
        }
    }
}
