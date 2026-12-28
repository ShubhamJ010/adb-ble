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
public class ClipboardSyncActivity extends ClipboardSyncActivityImagePush {
    void handleIntent(Intent intent) {
        if (intent == null) {
            if (!hasPendingWork()) finishNow();
            return;
        }
        String action = intent.getAction();
        // Share-sheet payloads arrive directly in the intent, independent of focus work.
        if (Intent.ACTION_SEND_MULTIPLE.equals(action)) {
            handleSendMultiple(intent);
            return;
        }
        if (Intent.ACTION_SEND.equals(action)) {
            handleSend(intent);
            return;
        }
        handleLocalIntent(intent);
    }
    private void handleSendMultiple(Intent intent) {
        List<Uri> uris = extractSharedUris(intent);
        if (uris.isEmpty()) {
            toast("Nothing to send");
        } else {
            // A batch is never the clipboard path: it goes to the ghost flow.
            deliverShare(uris, intent.getType());
        }
        if (!hasPendingWork()) finishNow();
    }
    private void handleSend(Intent intent) {
        Uri shared = extractSharedUri(intent);
        if (shared != null) {
            deliverSharedUri(shared, intent.getType());
        } else {
            CharSequence extra = intent.getCharSequenceExtra(Intent.EXTRA_TEXT);
            deliverManual(extra != null ? extra.toString() : null, "Nothing to send", true);
        }
        if (!hasPendingWork()) finishNow();
    }
    private void deliverSharedUri(Uri shared, String type) {
        String mime = resolveMime(shared, type);
        long size = shareSize(shared);
        // ADR-008: single image <= 12 MB uses clipboard only when opted in.
        if (isImageMime(mime) && size > 0 && size <= ClipImageServer.MAX_IMAGE_BYTES
                && AdbBleService.isAutoCopySharedImageEnabled(this)) {
            deliverManualImage(shared, mime, "Nothing to send", true);
        } else {
            deliverShare(Collections.singletonList(shared), type);
        }
    }
    private void handleLocalIntent(Intent intent) {
        int src = intent.getIntExtra(EXTRA_SOURCE, SOURCE_TILE);
        if (isFinishing()) {
            finishForRelaunch(intent, src);
            return;
        }
        storePendingIntent(intent, src);
        if (!hasPendingWork()) {
            finishNow();
            return;
        }
        handler.removeCallbacks(focusTimeout);
        handler.postDelayed(focusTimeout, FOCUS_TIMEOUT_MS);
        if (hasWindowFocus()) {
            runPendingWork();
        }
    }
    private void finishForRelaunch(Intent intent, int src) {
        if (!intent.getBooleanExtra(EXTRA_RELAUNCHED, false)) {
            AdbBleService.relaunchClipSyncActivity(this, intent);
        } else if (src == SOURCE_MAC_PULL) {
            completePull(intent.getLongExtra(EXTRA_PULL_ID, 0L), null);
        }
    }
    private void storePendingIntent(Intent intent, int src) {
        if (src == SOURCE_PUSH) {
            String text = intent.getStringExtra(EXTRA_PUSH_TEXT);
            if (text != null && !text.trim().isEmpty()) {
                pendingPushText = text;
                pendingPushImageName = null;
                pendingPushImageMime = null;
            }
        } else if (src == SOURCE_PUSH_IMAGE) {
            String name = intent.getStringExtra(EXTRA_PUSH_IMAGE_NAME);
            if (name != null && !name.isEmpty()) {
                pendingPushImageName = name;
                pendingPushImageMime = intent.getStringExtra(EXTRA_PUSH_IMAGE_MIME);
                pendingPushText = null;
            }
        } else if (src == SOURCE_MAC_PULL) {
            wantPull = true;
            pendingPullId = intent.getLongExtra(EXTRA_PULL_ID, 0L);
        } else {
            wantTile = true;
        }
    }
    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        disableAnimations();
        handleIntent(getIntent());
    }
    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        handleIntent(intent);
    }
}
