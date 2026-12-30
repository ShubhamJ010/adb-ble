package in.sj010.adbble.clipboard;

import in.sj010.adbble.provider.ClipFileProvider;
import in.sj010.adbble.service.AdbBleService;
import in.sj010.adbble.transfer.ClipImageServer;

import android.content.ClipData;
import android.content.ClipDescription;
import android.content.ClipboardManager;
import android.content.Context;
import android.graphics.BitmapFactory;
import android.net.Uri;
import android.util.Log;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.InputStream;

final class ClipboardSyncActivityImagePush {
    private final ClipboardSyncActivityHost host;
    private final ClipboardSyncActivityDelivery delivery;
    private final ClipboardSyncActivityIntents intents;
    private final ClipboardSyncActivityTimeout timeout;
    private final ClipboardSyncActivityShare share;

    ClipboardSyncActivityImagePush(ClipboardSyncActivityHost host,
                                   ClipboardSyncActivityDelivery delivery,
                                   ClipboardSyncActivityIntents intents,
                                   ClipboardSyncActivityTimeout timeout,
                                   ClipboardSyncActivityShare share) {
        this.host = host;
        this.delivery = delivery;
        this.intents = intents;
        this.timeout = timeout;
        this.share = share;
    }

    void applyPushImage(String filename, String rawMime) {
        if (filename == null || filename.isEmpty() || filename.contains("/") || filename.contains("..")) {
            return;
        }
        File file = new File(new File(host.activity.getCacheDir(), "clip_images"), filename);
        if (!file.exists()) {
            Log.w(ClipboardSyncActivityHost.TAG, "Mac image missing for focus write: " + filename);
            return;
        }
        String mime = (rawMime != null && rawMime.startsWith("image/")) ? rawMime : "image/png";
        try {
            ClipboardManager cm = (ClipboardManager) host.activity.getSystemService(Context.CLIPBOARD_SERVICE);
            if (cm == null) {
                Log.w(ClipboardSyncActivityHost.TAG, "Clipboard service missing; Mac image clip not applied");
                return;
            }
            Uri contentUri = Uri.parse("content://" + ClipFileProvider.AUTHORITY + "/" + filename);
            ClipDescription desc = new ClipDescription("Mac Image", new String[]{mime});
            cm.setPrimaryClip(new ClipData(desc, new ClipData.Item(contentUri)));
            Log.i(ClipboardSyncActivityHost.TAG, "Applied Mac image clip via focus reader (" + filename + ")");
        } catch (Throwable t) {
            Log.w(ClipboardSyncActivityHost.TAG, "Failed applying Mac image clip", t);
        }
    }
    InputStream openSharedImageStream(Uri uri) {
        if (!delivery.isSafeContentUri(uri)) return null;
        try (InputStream is = host.activity.getContentResolver().openInputStream(uri)) {
            if (is == null) return null;
            ByteArrayOutputStream baos = new ByteArrayOutputStream();
            byte[] buf = new byte[8192];
            int total = 0;
            int n;
            while ((n = is.read(buf)) != -1) {
                total += n;
                if (total > ClipImageServer.MAX_IMAGE_BYTES) {
                    Log.w(ClipboardSyncActivityHost.TAG, "Shared image exceeds max size: " + uri);
                    return null;
                }
                baos.write(buf, 0, n);
            }
            byte[] bytes = baos.toByteArray();
            BitmapFactory.Options opts = new BitmapFactory.Options();
            opts.inJustDecodeBounds = true;
            BitmapFactory.decodeByteArray(bytes, 0, bytes.length, opts);
            if (opts.outWidth <= 0 || opts.outHeight <= 0) {
                Log.w(ClipboardSyncActivityHost.TAG, "Shared URI is not a valid image: " + uri);
                return null;
            }
            return new ByteArrayInputStream(bytes);
        } catch (Throwable t) {
            Log.w(ClipboardSyncActivityHost.TAG, "Could not pre-open image URI: " + uri, t);
            return null;
        }
    }
    void deliverManualImage(Uri uri, String mimeType, String emptyToast, boolean isShare) {
        if (!delivery.isSafeContentUri(uri)) {
            delivery.toast(emptyToast);
            return;
        }
        // Open the input stream before this activity finishes so temporary URI
        // read grants from the share sheet or clipboard stay valid on ioExecutor.
        AdbBleService.pushManualImage(host.activity, openSharedImageStream(uri), uri, mimeType, isShare);
    }
    void runPendingWork() {
        if (!intents.hasPendingWork()) return;
        host.handler.removeCallbacks(timeout.focusTimeout);

        boolean doPull = host.wantPull;
        long pullId = host.pendingPullId;
        boolean doTile = host.wantTile;
        String push = host.pendingPushText;
        String pushImageName = host.pendingPushImageName;
        String pushImageMime = host.pendingPushImageMime;
        delivery.clearPendingWork();

        // Read before writing so a pending pull/tile never reads our own Mac push.
        if (doPull || doTile) {
            ClipboardSyncActivityShare.ClipReadResult clip = share.readPrimaryClip();
            if (doPull) {
                intents.completePull(pullId, clip.text);
            }
            if (doTile) {
                if (clip.imageUri != null) {
                    deliverManualImage(clip.imageUri, clip.imageMime, "Clipboard empty", false);
                } else {
                    delivery.deliverManual(clip.text, "Clipboard empty", false);
                }
            }
        }
        if (push != null) {
            share.applyPush(push);
        }
        if (pushImageName != null) {
            applyPushImage(pushImageName, pushImageMime);
        }
        intents.finishNow();
    }
}
