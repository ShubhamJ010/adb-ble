package in.sj010.adbble.clipboard;

import in.sj010.adbble.service.AdbBleService;
import in.sj010.adbble.transfer.ShareStore;

import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.ContentResolver;
import android.content.Context;
import android.net.Uri;
import android.util.Log;

import java.util.ArrayList;
import java.util.List;

abstract class ClipboardSyncActivityShare extends ClipboardSyncActivityTimeout {
    ShareStore.Input buildShareInput(Uri uri, String name, long size, String mime, String path) {
        if (path != null) return new ShareStore.Input(name, size, mime, path, null);
        if (!ContentResolver.SCHEME_CONTENT.equals(uri.getScheme())) return null;
        try {
            return new ShareStore.Input(name, size, mime, path, openContentStream(uri));
        } catch (Throwable t) {
            Log.w(TAG, "Could not open shared URI: " + uri, t);
            return null;
        }
    }
    String resolveMime(Uri uri, String hint) {
        String image = ClipboardMonitor.resolveImageMimeIfImage(this, uri, hint);
        if (image != null) return image;
        if (hint != null && !hint.isEmpty() && !hint.contains("*")) return hint;
        String resolved = getContentResolver().getType(uri);
        return resolved != null ? resolved : "application/octet-stream";
    }
    /**
     * Stages a Share Sheet batch for the Mac (ADR-008). Streams are opened here,
     * so the service keeps its read grant after this translucent activity ends.
     */
    void deliverShare(List<Uri> uris, String typeHint) {
        List<ShareStore.Input> inputs = new ArrayList<>();
        for (Uri uri : uris) {
            if (!isSafeContentUri(uri)) continue;
            String[] meta = ShareStore.describe(this, uri);
            long size;
            try {
                size = Long.parseLong(meta[1]);
            } catch (NumberFormatException e) {
                size = -1;
            }
            String path = ShareStore.sdcardPath(this, uri);
            ShareStore.Input input = buildShareInput(uri, meta[0], size, resolveMime(uri, typeHint), path);
            if (input == null) continue;
            inputs.add(input);
        }
        if (inputs.isEmpty()) {
            toast("Nothing to send");
            return;
        }
        AdbBleService.pushManualShare(this, inputs);
        toast("Waiting for Mac");
    }
    long shareSize(Uri uri) {
        try {
            return Long.parseLong(ShareStore.describe(this, uri)[1]);
        } catch (Throwable ignored) {
            return -1;
        }
    }
    // --- write door: apply a Mac clip that Shizuku could not write ------------

    void applyPush(String rawText) {
        String text = rawText != null ? rawText.trim() : "";
        if (text.isEmpty()) return;
        try {
            ClipboardManager cm = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
            if (cm == null) {
                Log.w(TAG, "Clipboard service missing; Mac clip not applied");
                return;
            }
            // The focused window is allowed to own the clip, and the guard keeps
            // the Android from sending this push straight back to the Mac.
            ClipboardEchoGuard.get().markText(text);
            cm.setPrimaryClip(ClipData.newPlainText("mac_ble_sync", text));
            Log.i(TAG, "Applied Mac clip via focus reader (" + text.length() + " chars)");
        } catch (Throwable t) {
            ClipboardEchoGuard.get().clearTextIfMatches(text);
            Log.w(TAG, "Failed applying Mac clip", t);
        }
    }
    static final class ClipReadResult {
        final String text;
        final Uri imageUri;
        final String imageMime;

        ClipReadResult(String text, Uri imageUri, String imageMime) {
            this.text = text;
            this.imageUri = imageUri;
            this.imageMime = imageMime;
        }
    }
    // --- focus door: read the primary clip once focus lands ------------------

    ClipReadResult readPrimaryClip() {
        try {
            ClipboardManager cm = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
            ClipData clip = cm != null ? cm.getPrimaryClip() : null;
            if (clip == null || clip.getItemCount() == 0) {
                return new ClipReadResult(null, null, null);
            }
            ClipData.Item item = clip.getItemAt(0);
            Uri uri = item != null ? item.getUri() : null;
            String imageMime = ClipboardMonitor.resolveImageMime(this, clip.getDescription(), uri);
            if (imageMime != null) {
                return new ClipReadResult(null, uri, imageMime);
            }
            CharSequence coerced = item != null ? item.coerceToText(this) : null;
            String text = coerced != null ? coerced.toString().trim() : "";
            if (text.isEmpty()) {
                return new ClipReadResult(null, null, null);
            }
            if (ClipboardEchoGuard.get().consumeTextEcho(text)) {
                Log.i(TAG, "Skipping echo of clip pushed from Mac");
                return new ClipReadResult(null, null, null);
            }
            return new ClipReadResult(text, null, null);
        } catch (Throwable t) {
            Log.w(TAG, "Failed reading primary clip", t);
            return new ClipReadResult(null, null, null);
        }
    }
    static boolean isImageMime(String mime) {
        return mime != null && mime.startsWith("image/");
    }
    @Override
    protected void onDestroy() {
        handler.removeCallbacksAndMessages(null);
        boolean doPull = wantPull;
        long pullId = pendingPullId;
        clearPendingWork();
        if (doPull) {
            completePull(pullId, null);
        }
        super.onDestroy();
    }
}
