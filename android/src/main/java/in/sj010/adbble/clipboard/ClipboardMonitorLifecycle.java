package in.sj010.adbble.clipboard;

import in.sj010.adbble.FileOps;

import in.sj010.adbble.IdlePool;
import in.sj010.adbble.R;
import in.sj010.adbble.adb.ShizukuShell;
import in.sj010.adbble.provider.ClipFileProvider;
import in.sj010.adbble.transfer.ClipImageServer;

import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.ContentUris;
import android.content.Context;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.database.ContentObserver;
import android.database.Cursor;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Environment;
import android.os.Handler;
import android.os.Looper;
import android.provider.MediaStore;
import android.util.Log;

import java.io.File;
import java.io.FileInputStream;
import java.io.InputStream;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Set;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.atomic.AtomicInteger;

import moe.shizuku.server.IRemoteProcess;
import moe.shizuku.server.IShizukuService;
import rikka.shizuku.Shizuku;

/**
 * Monitors Android primary clipboard changes and optional auto-sync screenshots.
 * Uses Shizuku to grant background READ_CLIPBOARD appop on Android 10+.
 */
abstract class ClipboardMonitorLifecycle extends ClipboardMonitorHookScheduler {
    public synchronized void start() {
        if (isStarted) return;
        isStarted = true;
        // Connection-gated: the Shizuku clipboard listener is not installed
        // while the Mac is away, so copies on the phone stay local and cheap.
        if (macConnected) hookPrivileged();
        syncScreenshotObserver();
        Log.i(TAG, "Clipboard monitor started (autoSyncScreenshots=" + isAutoSyncScreenshotsEnabled() + ")");
    }
    public void stop() {
        final Object svc;
        final Object proxy;
        synchronized (this) {
            if (!isStarted) return;
            isStarted = false;
            svc = shizukuClipboardService;
            proxy = clipListenerProxy;
            resetPrivilegedHook();
            unregisterScreenshotObserver();
        }
        if (svc != null && proxy != null) {
            try {
                ioExecutor.execute(() -> removeClipboardListener(svc, proxy));
            } catch (RejectedExecutionException ignored) {
            }
        }
        ioExecutor.shutdown();
        Log.i(TAG, "Clipboard monitor stopped");
    }
    /** Gates screenshot observer and clipboard image staging on Mac connection state. */
    public synchronized void setMacConnected(boolean connected) {
        if (this.macConnected == connected) return;
        this.macConnected = connected;
        if (!isStarted) return;
        if (connected) {
            hookPrivileged();
        } else {
            unhookPrivileged();
        }
        syncScreenshotObserver();
    }
    public synchronized void setSyncClipboardImages(boolean enabled) {
        this.syncClipboardImagesEnabled = enabled;
        SharedPreferences prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE);
        SharedPreferences.Editor editor = prefs.edit().putBoolean(KEY_SYNC_CLIPBOARD_IMAGES, enabled);
        if (!enabled) {
            autoSyncScreenshotsEnabled = false;
            editor.putBoolean(KEY_AUTO_SYNC_SCREENSHOTS, false);
        }
        editor.apply();
        Log.i(TAG, "Sync clipboard images set to " + enabled);
        if (!enabled && isStarted) syncScreenshotObserver();
    }
    public synchronized void setAutoSyncScreenshots(boolean enabled) {
        enabled = enabled && syncClipboardImagesEnabled;
        this.autoSyncScreenshotsEnabled = enabled;
        SharedPreferences prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE);
        prefs.edit().putBoolean(KEY_AUTO_SYNC_SCREENSHOTS, enabled).apply();
        Log.i(TAG, "Auto-sync screenshots set to " + enabled);
        if (!isStarted) return;
        syncScreenshotObserver();
    }
    /**
     * Stages an image from an already-opened stream (while temporary URI grants
     * were held) or falls back to reading {@code fallbackUri} via ContentResolver/Shizuku.
     */
    public StagedImage stageImageInput(InputStream openedStream, Uri fallbackUri, String mimeType) {
        String effectiveMime = (mimeType != null && mimeType.startsWith("image/")) ? mimeType : "image/png";
        if (openedStream != null) {
            File destFile = ClipImageServer.newClipImageFile(context, "phone_clip_", effectiveMime);
            try (InputStream is = openedStream) {
                String sha = ClipImageServer.streamBoundedToFileWithSha256(is, destFile, ClipImageServer.MAX_IMAGE_BYTES);
                if (sha != null) {
                    return new StagedImage(destFile, destFile.length(), sha);
                }
            } catch (Throwable t) {
                Log.w(TAG, "Error streaming opened image input", t);
            }
            //noinspection ResultOfMethodCallIgnored
            FileOps.delete(destFile);
        }
        return fallbackUri != null ? streamUriToClipFile(fallbackUri, effectiveMime) : null;
    }
    boolean invokeShizukuSetPrimaryClip(ClipData clip) {
        Object svc = shizukuClipboardService;
        if (svc == null) {
            Log.w(TAG, "Cannot set clipboard, Shizuku clipboard service not ready");
            return false;
        }
        try {
            if (cachedSetPrimaryClipMethod == null) {
                Class<?> iface = clipboardInterface(svc);
                cachedSetPrimaryClipMethod = iface != null ? findMethod(iface, "setPrimaryClip") : null;
            }
            if (cachedSetPrimaryClipMethod == null) return false;
            Class<?>[] pTypes = cachedSetPrimaryClipMethod.getParameterTypes();
            Object[] invokeArgs = new Object[pTypes.length];
            invokeArgs[0] = clip;
            if (pTypes.length > 1) invokeArgs[1] = "com.android.shell";
            if (pTypes.length > 2) invokeArgs[2] = null; // attributionTag
            if (pTypes.length > 3) invokeArgs[3] = 0;    // userId
            if (pTypes.length > 4) invokeArgs[4] = 0;    // deviceId
            cachedSetPrimaryClipMethod.invoke(svc, invokeArgs);
            return true;
        } catch (Throwable t) {
            if (isDeadBinder(t)) resetPrivilegedHook();
            Log.e(TAG, "Failed setting clipboard via Shizuku", t);
            return false;
        }
    }
}
