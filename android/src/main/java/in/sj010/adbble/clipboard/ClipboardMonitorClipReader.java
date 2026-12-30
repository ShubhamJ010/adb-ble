package in.sj010.adbble.clipboard;

import in.sj010.adbble.FileOps;

import android.content.ClipData;
import android.net.Uri;
import android.util.Log;

import rikka.shizuku.Shizuku;

final class ClipboardMonitorClipReader {
    private final ClipboardMonitorState state;
    private final ClipboardMonitorPrivilegedBridge bridge;
    private final ClipboardMonitorContentReader contentReader;
    private final ClipboardMonitorHelpers helpers;

    ClipboardMonitorClipReader(ClipboardMonitorState state,
                               ClipboardMonitorPrivilegedBridge bridge,
                               ClipboardMonitorContentReader contentReader,
                               ClipboardMonitorHelpers helpers) {
        this.state = state;
        this.bridge = bridge;
        this.contentReader = contentReader;
        this.helpers = helpers;
    }

    boolean checkAndReadClipboardViaShizuku(boolean force) {
        if (!force && !state.macConnected) return false;
        long now = System.currentTimeMillis();
        if (!force && now - state.lastClipTime < ClipboardMonitorState.DEBOUNCE_MS) {
            return true;
        }
        state.lastClipTime = now;
        Object svc = state.shizukuClipboardService;
        java.lang.reflect.Method readMethod = state.getPrimaryClipMethod;
        if (svc == null || readMethod == null) return false;
        try {
            ClipData clip = invokePrimaryClip(svc, readMethod);
            if (clip == null || clip.getItemCount() == 0) {
                Log.i(ClipboardMonitorState.TAG, "Primary clip is null or empty");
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
            if (ClipboardMonitorHelpers.isDeadBinder(t)) bridge.resetPrivilegedHook();
            Log.e(ClipboardMonitorState.TAG, "Error reading clipboard via Shizuku", t);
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
        Log.i(ClipboardMonitorState.TAG, "Primary clip check: mimeCount=" + (desc != null ? desc.getMimeTypeCount() : 0)
                + (desc != null && desc.getMimeTypeCount() > 0 ? " firstMime=" + desc.getMimeType(0) : "")
                + " uri=" + uri + " hasText=" + (item != null && item.getText() != null));
    }
    private boolean handleClipboardImage(android.content.ClipDescription desc, android.net.Uri uri) {
        String mimeType = ClipboardMonitorHelpers.resolveImageMime(state.context, desc, uri);
        if (mimeType == null || uri == null) return false;
        if (!state.macConnected) {
            Log.d(ClipboardMonitorState.TAG, "Clipboard image ignored (Mac disconnected)");
            return true;
        }
        if (!state.syncClipboardImagesEnabled) {
            Log.i(ClipboardMonitorState.TAG, "Clipboard image ignored (sync_clipboard_images is off)");
            return true;
        }
        ClipboardMonitor.StagedImage staged = contentReader.streamUriToClipFile(uri, mimeType);
        if (staged == null) return false;
        if (ClipboardEchoGuard.get().consumeShaEcho(staged.sha256)) {
            //noinspection ResultOfMethodCallIgnored
            FileOps.delete(staged.file);
            Log.i(ClipboardMonitorState.TAG, "Skipping echo of image pushed from Mac (sha="
                    + staged.sha256.substring(0, Math.min(8, staged.sha256.length())) + ")");
            return true;
        }
        Log.i(ClipboardMonitorState.TAG, "New image captured via Shizuku (" + staged.sizeBytes + " bytes, mime=" + mimeType +
                ", sha=" + staged.sha256.substring(0, Math.min(8, staged.sha256.length())) + ")");
        if (state.imageListener != null) {
            state.imageListener.onImageChanged(staged.file, staged.sizeBytes, mimeType,
                    staged.sha256, ClipItem.ORIGIN_PHONE_COPY, null);
        }
        return true;
    }
    private void handleClipboardText(ClipData.Item item, boolean force) {
        CharSequence text = item != null ? item.coerceToText(state.context) : null;
        if (text == null || text.length() <= 0) return;
        String str = text.toString();
        // Only the change right after a Mac push can be that push's echo.
        if (ClipboardEchoGuard.get().consumeTextEcho(str)) {
            Log.i(ClipboardMonitorState.TAG, "Skipping echo of clip pushed from Mac");
            return;
        }
        ClipItem pushed = state.history.pushText(str, ClipItem.ORIGIN_PHONE_COPY, null);
        if (pushed == null) return;
        Log.i(ClipboardMonitorState.TAG, "New clip captured via Shizuku (" + str.length() + " chars): " +
                (str.length() > 30 ? str.substring(0, 30) + "..." : str));
        if (!force && state.listener != null) {
            state.listener.onClipboardChanged(pushed);
        }
    }
    /**
     * Synchronously refreshes the primary clip cache through Shizuku on the
     * caller's background thread. Returns false if Shizuku is unhooked or died.
     */
    boolean refreshNowSync() {
        if (!state.isStarted || !bridge.isPrivilegedReadReady()) return false;
        return checkAndReadClipboardViaShizuku(true);
    }
    void syncScreenshotObserver() {
        if (state.macConnected && state.autoSyncScreenshotsEnabled) {
            helpers.registerScreenshotObserver();
        } else {
            helpers.unregisterScreenshotObserver();
        }
    }
    boolean isSyncClipboardImagesEnabled() {
        return state.syncClipboardImagesEnabled;
    }
}
