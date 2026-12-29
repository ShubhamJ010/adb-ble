package in.sj010.adbble.clipboard;

import in.sj010.adbble.FileOps;

import android.content.ClipData;
import android.net.Uri;
import android.util.Log;

import rikka.shizuku.Shizuku;

abstract class ClipboardMonitorClipReader extends ClipboardMonitorHelpers {
    boolean checkAndReadClipboardViaShizuku(boolean force) {
        if (!force && !macConnected) return false;
        long now = System.currentTimeMillis();
        if (!force && now - lastClipTime < DEBOUNCE_MS) {
            return true;
        }
        lastClipTime = now;
        Object svc = shizukuClipboardService;
        java.lang.reflect.Method readMethod = getPrimaryClipMethod;
        if (svc == null || readMethod == null) return false;
        try {
            ClipData clip = invokePrimaryClip(svc, readMethod);
            if (clip == null || clip.getItemCount() == 0) {
                Log.i(TAG, "Primary clip is null or empty");
                return true;
            }
            android.content.ClipDescription desc = clip.getDescription();
            ClipData.Item item = clip.getItemAt(0);
            android.net.Uri uri = item != null ? item.getUri() : null;
            logPrimaryClip(desc, uri, item);
            if (handleClipboardImage(desc, uri)) return true;
            handleClipboardText(item, force);
            return true;
        } catch (Throwable t) {
            if (isDeadBinder(t)) resetPrivilegedHook();
            Log.e(TAG, "Error reading clipboard via Shizuku", t);
            return false;
        }
    }
    private static ClipData invokePrimaryClip(Object svc, java.lang.reflect.Method readMethod)
            throws Exception {
        Class<?>[] pTypes = readMethod.getParameterTypes();
        Object[] args = new Object[pTypes.length];
        args[0] = "com.android.shell";
        if (pTypes.length > 1) args[1] = null; // attributionTag
        if (pTypes.length > 2) args[2] = 0;    // userId
        if (pTypes.length > 3) args[3] = 0;    // deviceId
        return (ClipData) readMethod.invoke(svc, args);
    }
    private static void logPrimaryClip(android.content.ClipDescription desc, android.net.Uri uri,
                                       ClipData.Item item) {
        Log.i(TAG, "Primary clip check: mimeCount=" + (desc != null ? desc.getMimeTypeCount() : 0)
                + (desc != null && desc.getMimeTypeCount() > 0 ? " firstMime=" + desc.getMimeType(0) : "")
                + " uri=" + uri + " hasText=" + (item != null && item.getText() != null));
    }
    private boolean handleClipboardImage(android.content.ClipDescription desc, android.net.Uri uri) {
        String mimeType = resolveImageMime(context, desc, uri);
        if (mimeType == null || uri == null) return false;
        if (!macConnected) {
            Log.d(TAG, "Clipboard image ignored (Mac disconnected)");
            return true;
        }
        if (!syncClipboardImagesEnabled) {
            Log.i(TAG, "Clipboard image ignored (sync_clipboard_images is off)");
            return true;
        }
        StagedImage staged = streamUriToClipFile(uri, mimeType);
        if (staged == null) return false;
        if (ClipboardEchoGuard.get().consumeShaEcho(staged.sha256)) {
            //noinspection ResultOfMethodCallIgnored
            FileOps.delete(staged.file);
            Log.i(TAG, "Skipping echo of image pushed from Mac (sha=" + staged.sha256.substring(0, Math.min(8, staged.sha256.length())) + ")");
            return true;
        }
        Log.i(TAG, "New image captured via Shizuku (" + staged.sizeBytes + " bytes, mime=" + mimeType +
                ", sha=" + staged.sha256.substring(0, Math.min(8, staged.sha256.length())) + ")");
        if (imageListener != null) {
            imageListener.onImageChanged(staged.file, staged.sizeBytes, mimeType,
                    staged.sha256, ClipItem.ORIGIN_PHONE_COPY, null);
        }
        return true;
    }
    private void handleClipboardText(ClipData.Item item, boolean force) {
        CharSequence text = item != null ? item.coerceToText(context) : null;
        if (text == null || text.length() <= 0) return;
        String str = text.toString();
        // Only the change right after a Mac push can be that push's echo.
        if (ClipboardEchoGuard.get().consumeTextEcho(str)) {
            Log.i(TAG, "Skipping echo of clip pushed from Mac");
            return;
        }
        ClipItem pushed = history.pushText(str, ClipItem.ORIGIN_PHONE_COPY, null);
        if (pushed == null) return;
        Log.i(TAG, "New clip captured via Shizuku (" + str.length() + " chars): " +
                (str.length() > 30 ? str.substring(0, 30) + "..." : str));
        if (!force && listener != null) {
            listener.onClipboardChanged(pushed);
        }
    }
    /**
     * Synchronously refreshes the primary clip cache through Shizuku on the
     * caller's background thread. Returns false if Shizuku is unhooked or died.
     */
    public boolean refreshNowSync() {
        if (!isStarted || !isPrivilegedReadReady()) return false;
        return checkAndReadClipboardViaShizuku(true);
    }
    void syncScreenshotObserver() {
        if (macConnected && autoSyncScreenshotsEnabled) {
            registerScreenshotObserver();
        } else {
            unregisterScreenshotObserver();
        }
    }
    public boolean isSyncClipboardImagesEnabled() {
        return syncClipboardImagesEnabled;
    }
}
