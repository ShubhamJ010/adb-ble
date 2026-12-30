package in.sj010.adbble.clipboard;

import in.sj010.adbble.FileOps;

import in.sj010.adbble.transfer.ClipImageServer;

import android.content.ClipData;
import android.content.Context;
import android.content.SharedPreferences;
import android.net.Uri;
import android.util.Log;

import java.io.File;
import java.io.InputStream;
import java.util.concurrent.RejectedExecutionException;

import rikka.shizuku.Shizuku;

final class ClipboardMonitorLifecycle {
    private final ClipboardMonitorState state;
    private final ClipboardMonitorPrivilegedBridge bridge;
    private final ClipboardMonitorContentReader contentReader;
    private final ClipboardMonitorHelpers helpers;
    private final ClipboardMonitorClipReader clipReader;
    private final ClipboardMonitorHookScheduler hookScheduler;

    ClipboardMonitorLifecycle(ClipboardMonitorState state,
                              ClipboardMonitorPrivilegedBridge bridge,
                              ClipboardMonitorContentReader contentReader,
                              ClipboardMonitorHelpers helpers,
                              ClipboardMonitorClipReader clipReader,
                              ClipboardMonitorHookScheduler hookScheduler) {
        this.state = state;
        this.bridge = bridge;
        this.contentReader = contentReader;
        this.helpers = helpers;
        this.clipReader = clipReader;
        this.hookScheduler = hookScheduler;
    }

    void start() {
        synchronized (state) {
            if (state.isStarted) return;
            state.isStarted = true;
            // Connection-gated: the Shizuku clipboard listener is not installed
            // while the Mac is away, so copies on the phone stay local and cheap.
            if (state.macConnected) hookScheduler.hookPrivileged();
            clipReader.syncScreenshotObserver();
            Log.i(ClipboardMonitorState.TAG, "Clipboard monitor started (autoSyncScreenshots="
                    + helpers.isAutoSyncScreenshotsEnabled() + ")");
        }
    }
    void stop() {
        final Object svc;
        final Object proxy;
        synchronized (state) {
            if (!state.isStarted) return;
            state.isStarted = false;
            svc = state.shizukuClipboardService;
            proxy = state.clipListenerProxy;
            bridge.resetPrivilegedHook();
            helpers.unregisterScreenshotObserver();
        }
        if (svc != null && proxy != null) {
            try {
                state.ioExecutor.execute(() -> ClipboardMonitorPrivilegedBridge.removeClipboardListener(svc, proxy));
            } catch (RejectedExecutionException ignored) {
            }
        }
        state.ioExecutor.shutdown();
        Log.i(ClipboardMonitorState.TAG, "Clipboard monitor stopped");
    }
    /** Gates screenshot observer and clipboard image staging on Mac connection state. */
    void setMacConnected(boolean connected) {
        synchronized (state) {
            if (state.macConnected == connected) return;
            state.macConnected = connected;
            if (!state.isStarted) return;
            if (connected) {
                hookScheduler.hookPrivileged();
            } else {
                bridge.unhookPrivileged();
            }
            clipReader.syncScreenshotObserver();
        }
    }
    void setSyncClipboardImages(boolean enabled) {
        synchronized (state) {
            state.syncClipboardImagesEnabled = enabled;
            SharedPreferences prefs = state.context.getSharedPreferences(
                    ClipboardMonitorState.PREFS_NAME, Context.MODE_PRIVATE);
            SharedPreferences.Editor editor = prefs.edit().putBoolean(
                    ClipboardMonitorState.KEY_SYNC_CLIPBOARD_IMAGES, enabled);
            if (!enabled) {
                state.autoSyncScreenshotsEnabled = false;
                editor.putBoolean(ClipboardMonitorState.KEY_AUTO_SYNC_SCREENSHOTS, false);
            }
            editor.apply();
            Log.i(ClipboardMonitorState.TAG, "Sync clipboard images set to " + enabled);
            if (!enabled && state.isStarted) clipReader.syncScreenshotObserver();
        }
    }
    void setAutoSyncScreenshots(boolean enabled) {
        synchronized (state) {
            enabled = enabled && state.syncClipboardImagesEnabled;
            state.autoSyncScreenshotsEnabled = enabled;
            SharedPreferences prefs = state.context.getSharedPreferences(
                    ClipboardMonitorState.PREFS_NAME, Context.MODE_PRIVATE);
            prefs.edit().putBoolean(ClipboardMonitorState.KEY_AUTO_SYNC_SCREENSHOTS, enabled).apply();
            Log.i(ClipboardMonitorState.TAG, "Auto-sync screenshots set to " + enabled);
            if (!state.isStarted) return;
            clipReader.syncScreenshotObserver();
        }
    }
    /**
     * Stages an image from an already-opened stream (while temporary URI grants
     * were held) or falls back to reading {@code fallbackUri} via ContentResolver/Shizuku.
     */
    ClipboardMonitor.StagedImage stageImageInput(InputStream openedStream, Uri fallbackUri, String mimeType) {
        String effectiveMime = (mimeType != null && mimeType.startsWith("image/")) ? mimeType : "image/png";
        if (openedStream != null) {
            File destFile = ClipImageServer.newClipImageFile(state.context, "phone_clip_", effectiveMime);
            try (InputStream is = openedStream) {
                String sha = ClipImageServer.streamBoundedToFileWithSha256(is, destFile, ClipImageServer.MAX_IMAGE_BYTES);
                if (sha != null) {
                    return new ClipboardMonitor.StagedImage(destFile, destFile.length(), sha);
                }
            } catch (Throwable t) {
                Log.w(ClipboardMonitorState.TAG, "Error streaming opened image input", t);
            }
            //noinspection ResultOfMethodCallIgnored
            FileOps.delete(destFile);
        }
        return fallbackUri != null ? contentReader.streamUriToClipFile(fallbackUri, effectiveMime) : null;
    }
    boolean invokeShizukuSetPrimaryClip(ClipData clip) {
        Object svc = state.shizukuClipboardService;
        if (svc == null) {
            Log.w(ClipboardMonitorState.TAG, "Cannot set clipboard, Shizuku clipboard service not ready");
            return false;
        }
        try {
            if (state.cachedSetPrimaryClipMethod == null) {
                Class<?> iface = ClipboardMonitorPrivilegedBridge.clipboardInterface(svc);
                state.cachedSetPrimaryClipMethod = iface != null
                        ? ClipboardMonitorHelpers.findMethod(iface, "setPrimaryClip") : null;
            }
            if (state.cachedSetPrimaryClipMethod == null) return false;
            Class<?>[] pTypes = state.cachedSetPrimaryClipMethod.getParameterTypes();
            Object[] invokeArgs = new Object[pTypes.length];
            invokeArgs[0] = clip;
            if (pTypes.length > 1) invokeArgs[1] = "com.android.shell";
            if (pTypes.length > 2) invokeArgs[2] = null; // attributionTag
            if (pTypes.length > 3) invokeArgs[3] = 0;    // userId
            if (pTypes.length > 4) invokeArgs[4] = 0;    // deviceId
            state.cachedSetPrimaryClipMethod.invoke(svc, invokeArgs);
            return true;
        } catch (Throwable t) {
            if (ClipboardMonitorHelpers.isDeadBinder(t)) bridge.resetPrivilegedHook();
            Log.e(ClipboardMonitorState.TAG, "Failed setting clipboard via Shizuku", t);
            return false;
        }
    }
}
