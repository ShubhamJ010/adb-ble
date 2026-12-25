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
public class ClipboardSyncActivity extends Activity {
    private static final String TAG = "ClipboardSyncActivity";

    public static final String EXTRA_SOURCE = "in.sj010.adbble.CLIP_SOURCE";
    public static final String EXTRA_PULL_ID = "in.sj010.adbble.CLIP_PULL_ID";
    public static final String EXTRA_RELAUNCHED = "in.sj010.adbble.CLIP_RELAUNCHED";
    public static final String EXTRA_PUSH_TEXT = "in.sj010.adbble.CLIP_PUSH_TEXT";
    public static final String EXTRA_PUSH_IMAGE_NAME = "in.sj010.adbble.CLIP_PUSH_IMAGE_NAME";
    public static final String EXTRA_PUSH_IMAGE_MIME = "in.sj010.adbble.CLIP_PUSH_IMAGE_MIME";
    public static final int SOURCE_MAC_PULL = 0;
    public static final int SOURCE_TILE = 1;
    public static final int SOURCE_SHARE = 2;
    public static final int SOURCE_PUSH = 3;
    public static final int SOURCE_PUSH_IMAGE = 4;

    /** A Mac read times out at 4 s; answer well before that. */
    private static final long FOCUS_TIMEOUT_MS = 2500L;

    private static final class ClipReadResult {
        final String text;
        final Uri imageUri;
        final String imageMime;

        ClipReadResult(String text, Uri imageUri, String imageMime) {
            this.text = text;
            this.imageUri = imageUri;
            this.imageMime = imageMime;
        }
    }

    private final Handler handler = new Handler(Looper.getMainLooper());
    private final Runnable focusTimeout = this::onFocusTimeout;
    private boolean wantPull;
    private long pendingPullId;
    private boolean wantTile;
    private String pendingPushText;
    private String pendingPushImageName;
    private String pendingPushImageMime;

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

    @Override
    public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        if (hasFocus) {
            runPendingWork();
        }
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

    private void clearPendingWork() {
        wantPull = false;
        pendingPullId = 0L;
        wantTile = false;
        pendingPushText = null;
        pendingPushImageName = null;
        pendingPushImageMime = null;
    }

    private boolean hasPendingWork() {
        return wantPull || wantTile || pendingPushText != null || pendingPushImageName != null;
    }

    private void handleIntent(Intent intent) {
        if (intent == null) {
            if (!hasPendingWork()) finishNow();
            return;
        }
        // Share-sheet payloads arrive directly in the intent, independent of focus work.
        if (Intent.ACTION_SEND_MULTIPLE.equals(intent.getAction())) {
            List<Uri> uris = extractSharedUris(intent);
            if (uris.isEmpty()) {
                toast("Nothing to send");
            } else {
                // A batch is never the clipboard path: it goes to the ghost flow.
                deliverShare(uris, intent.getType());
            }
            if (!hasPendingWork()) finishNow();
            return;
        }
        if (Intent.ACTION_SEND.equals(intent.getAction())) {
            Uri shared = extractSharedUri(intent);
            if (shared != null) {
                String mime = resolveMime(shared, intent.getType());
                long size = shareSize(shared);
                // ADR-008: single image <= 12 MB uses clipboard only when opted in.
                if (isImageMime(mime) && size > 0 && size <= ClipImageServer.MAX_IMAGE_BYTES
                        && AdbBleService.isAutoCopySharedImageEnabled(this)) {
                    deliverManualImage(shared, mime, "Nothing to send", true);
                } else {
                    deliverShare(Collections.singletonList(shared), intent.getType());
                }
            } else {
                CharSequence extra = intent.getCharSequenceExtra(Intent.EXTRA_TEXT);
                deliverManual(extra != null ? extra.toString() : null, "Nothing to send", true);
            }
            if (!hasPendingWork()) finishNow();
            return;
        }

        int src = intent.getIntExtra(EXTRA_SOURCE, SOURCE_TILE);
        if (isFinishing()) {
            if (!intent.getBooleanExtra(EXTRA_RELAUNCHED, false)) {
                AdbBleService.relaunchClipSyncActivity(this, intent);
            } else if (src == SOURCE_MAC_PULL) {
                completePull(intent.getLongExtra(EXTRA_PULL_ID, 0L), null);
            }
            return;
        }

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

    private void runPendingWork() {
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

    // --- focus door: read the primary clip once focus lands ------------------

    private ClipReadResult readPrimaryClip() {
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

    @SuppressWarnings("deprecation")
    private Uri extractSharedUri(Intent intent) {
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
    private List<Uri> extractSharedUris(Intent intent) {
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

    private String resolveMime(Uri uri, String hint) {
        String image = ClipboardMonitor.resolveImageMimeIfImage(this, uri, hint);
        if (image != null) return image;
        if (hint != null && !hint.isEmpty() && !hint.contains("*")) return hint;
        String resolved = getContentResolver().getType(uri);
        return resolved != null ? resolved : "application/octet-stream";
    }

    private static boolean isImageMime(String mime) {
        return mime != null && mime.startsWith("image/");
    }

    private long shareSize(Uri uri) {
        try {
            return Long.parseLong(ShareStore.describe(this, uri)[1]);
        } catch (Throwable ignored) {
            return -1;
        }
    }

    private boolean isSafeContentUri(Uri uri) {
        if (uri == null) return false;
        if ("file".equals(uri.getScheme())) {
            // Only test/legacy senders hand out file URIs; never read app data.
            String path = uri.getPath();
            if (path == null || path.contains("..")) return false;
            try {
                String root = Environment.getExternalStorageDirectory().getCanonicalPath();
                String canonical = new File(path).getCanonicalPath();
                return canonical.startsWith(root + File.separator);
            } catch (Throwable ignored) {
                return false;
            }
        }
        if (!ContentResolver.SCHEME_CONTENT.equals(uri.getScheme())) {
            return false;
        }
        String authority = uri.getAuthority();
        if (authority == null || authority.isEmpty()
                || ClipFileProvider.AUTHORITY.equals(authority)
                || authority.startsWith(getPackageName())) {
            return false;
        }
        String path = uri.getPath();
        if (path != null && path.contains("..")) {
            return false;
        }
        ProviderInfo provider = getPackageManager().resolveContentProvider(authority, 0);
        return provider == null || (!getPackageName().equals(provider.packageName)
                && (provider.exported
                || checkUriPermission(uri, Process.myPid(), Process.myUid(),
                Intent.FLAG_GRANT_READ_URI_PERMISSION) == PackageManager.PERMISSION_GRANTED));
    }

    private void onFocusTimeout() {
        if (!hasPendingWork()) return;
        boolean doPull = wantPull;
        long pullId = pendingPullId;
        boolean hadPush = pendingPushText != null || pendingPushImageName != null;
        clearPendingWork();

        if (doPull) {
            completePull(pullId, null);
        }
        if (hadPush) {
            Log.w(TAG, "Window focus timed out; Mac clip left unapplied");
        } else {
            Log.w(TAG, "Window focus timed out; answering from cache");
        }
        finishNow();
    }

    // --- write door: apply a Mac clip that Shizuku could not write ------------

    private void applyPush(String rawText) {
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

    private void applyPushImage(String filename, String rawMime) {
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

    // --- delivery ------------------------------------------------------------

    private void completePull(long pullId, String text) {
        AdbBleService service = AdbBleService.getInstance();
        if (service != null) {
            service.completeFreshClip(pullId, text);
        }
    }

    /**
     * Stages a Share Sheet batch for the Mac (ADR-008). Streams are opened here,
     * so the service keeps its read grant after this translucent activity ends.
     */
    private void deliverShare(List<Uri> uris, String typeHint) {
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
            InputStream stream = null;
            if (path == null) {
                if (!ContentResolver.SCHEME_CONTENT.equals(uri.getScheme())) continue;
                try {
                    stream = getContentResolver().openInputStream(uri);
                } catch (Throwable t) {
                    Log.w(TAG, "Could not open shared URI: " + uri, t);
                    continue;
                }
                if (stream == null) continue;
            }
            inputs.add(new ShareStore.Input(meta[0], size, resolveMime(uri, typeHint), path, stream));
        }
        if (inputs.isEmpty()) {
            toast("Nothing to send");
            return;
        }
        AdbBleService.pushManualShare(this, inputs);
        toast("Waiting for Mac");
    }

    private void deliverManualImage(Uri uri, String mimeType, String emptyToast, boolean isShare) {
        if (!isSafeContentUri(uri)) {
            toast(emptyToast);
            return;
        }
        // Open the input stream before this activity finishes so temporary URI
        // read grants from the share sheet or clipboard stay valid on ioExecutor.
        AdbBleService.pushManualImage(this, openSharedImageStream(uri), uri, mimeType, isShare);
    }

    private InputStream openSharedImageStream(Uri uri) {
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

    private void deliverManual(String text, String emptyToast, boolean isShare) {
        String clean = text != null ? text.trim() : "";
        if (clean.isEmpty()) {
            toast(emptyToast);
            return;
        }
        int origin = isShare ? ClipItem.ORIGIN_SHARE : ClipItem.ORIGIN_TILE;
        AdbBleService service = AdbBleService.getInstance();
        if (service == null || !service.isMacConnected()) {
            AdbBleService.queueOfflineClip(this, clean, origin);
            toast("Saved for Mac");
            return;
        }
        if (!service.pushClipToMac(clean, origin)) {
            toast("Enable clipboard sync on Mac");
            return;
        }
        if (isShare) {
            toast("Sent to Mac");
        }
    }

    private void toast(String message) {
        try {
            Toast.makeText(this, message, Toast.LENGTH_SHORT).show();
        } catch (Throwable ignored) {
        }
    }

    private void finishNow() {
        handler.removeCallbacksAndMessages(null);
        disableAnimations();
        finish();
    }

    @SuppressWarnings("deprecation")
    private void disableAnimations() {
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
}
