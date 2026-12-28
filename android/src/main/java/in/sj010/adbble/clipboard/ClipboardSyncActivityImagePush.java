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
abstract class ClipboardSyncActivityImagePush extends ClipboardSyncActivityShare {
    void applyPushImage(String filename, String rawMime) {
        if (filename == null || filename.isEmpty() || filename.contains("/") || filename.contains("..")) {
            return;
        }
        File file = new File(new File(getCacheDir(), "clip_images"), filename);
        if (!file.exists()) {
            Log.w(TAG, "Mac image missing for focus write: " + filename);
            return;
        }
        String mime = (rawMime != null && rawMime.startsWith("image/")) ? rawMime : "image/png";
        try {
            ClipboardManager cm = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
            if (cm == null) {
                Log.w(TAG, "Clipboard service missing; Mac image clip not applied");
                return;
            }
            Uri contentUri = Uri.parse("content://" + ClipFileProvider.AUTHORITY + "/" + filename);
            ClipDescription desc = new ClipDescription("Mac Image", new String[]{mime});
            cm.setPrimaryClip(new ClipData(desc, new ClipData.Item(contentUri)));
            Log.i(TAG, "Applied Mac image clip via focus reader (" + filename + ")");
        } catch (Throwable t) {
            Log.w(TAG, "Failed applying Mac image clip", t);
        }
    }
    InputStream openSharedImageStream(Uri uri) {
        if (!isSafeContentUri(uri)) return null;
        try (InputStream is = getContentResolver().openInputStream(uri)) {
            if (is == null) return null;
            ByteArrayOutputStream baos = new ByteArrayOutputStream();
            byte[] buf = new byte[8192];
            int total = 0;
            int n;
            while ((n = is.read(buf)) != -1) {
                total += n;
                if (total > ClipImageServer.MAX_IMAGE_BYTES) {
                    Log.w(TAG, "Shared image exceeds max size: " + uri);
                    return null;
                }
                baos.write(buf, 0, n);
            }
            byte[] bytes = baos.toByteArray();
            BitmapFactory.Options opts = new BitmapFactory.Options();
            opts.inJustDecodeBounds = true;
            BitmapFactory.decodeByteArray(bytes, 0, bytes.length, opts);
            if (opts.outWidth <= 0 || opts.outHeight <= 0) {
                Log.w(TAG, "Shared URI is not a valid image: " + uri);
                return null;
            }
            return new ByteArrayInputStream(bytes);
        } catch (Throwable t) {
            Log.w(TAG, "Could not pre-open image URI: " + uri, t);
            return null;
        }
    }
    void deliverManualImage(Uri uri, String mimeType, String emptyToast, boolean isShare) {
        if (!isSafeContentUri(uri)) {
            toast(emptyToast);
            return;
        }
        // Open the input stream before this activity finishes so temporary URI
        // read grants from the share sheet or clipboard stay valid on ioExecutor.
        AdbBleService.pushManualImage(this, openSharedImageStream(uri), uri, mimeType, isShare);
    }
    void runPendingWork() {
        if (!hasPendingWork()) return;
        handler.removeCallbacks(focusTimeout);

        boolean doPull = wantPull;
        long pullId = pendingPullId;
        boolean doTile = wantTile;
        String push = pendingPushText;
        String pushImageName = pendingPushImageName;
        String pushImageMime = pendingPushImageMime;
        clearPendingWork();

        // Read before writing so a pending pull/tile never reads our own Mac push.
        if (doPull || doTile) {
            ClipReadResult clip = readPrimaryClip();
            if (doPull) {
                completePull(pullId, clip.text);
            }
            if (doTile) {
                if (clip.imageUri != null) {
                    deliverManualImage(clip.imageUri, clip.imageMime, "Clipboard empty", false);
                } else {
                    deliverManual(clip.text, "Clipboard empty", false);
                }
            }
        }
        if (push != null) {
            applyPush(push);
        }
        if (pushImageName != null) {
            applyPushImage(pushImageName, pushImageMime);
        }
        finishNow();
    }
    @Override
    public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        if (hasFocus) {
            runPendingWork();
        }
    }
}
