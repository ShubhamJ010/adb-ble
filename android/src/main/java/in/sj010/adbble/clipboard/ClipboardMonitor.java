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
public class ClipboardMonitor extends ClipboardMonitorLifecycle {
    public void setClipboardUri(android.net.Uri uri, String mimeType) {
        if (uri == null) return;
        final String effectiveMime = (mimeType != null) ? mimeType : "image/jpeg";
        ioExecutor.execute(() -> {
            android.content.ClipDescription desc = new android.content.ClipDescription("Image", new String[]{effectiveMime});
            ClipData clip = new ClipData(desc, new ClipData.Item(uri));
            if (invokeShizukuSetPrimaryClip(clip)) {
                Log.i(TAG, "Phone clipboard successfully set with URI via Shizuku shell! (" + uri + ")");
            }
        });
    }
    void applyClipWithFallback(ClipData clip, String label, Runnable onBeforeShizuku,
                                       Runnable onFailure, Runnable onUnavailable) {
        ioExecutor.execute(() -> {
            // A background write is refused unless WRITE_CLIPBOARD is allowed;
            // when it lands the clip stays ours, so try it before Shizuku.
            if (clipboardManager != null) {
                try {
                    clipboardManager.setPrimaryClip(clip);
                    Log.i(TAG, "Phone clipboard set directly (" + label + ")");
                    return;
                } catch (Throwable t) {
                    Log.d(TAG, "Direct clipboard write refused, trying Shizuku");
                }
            }
            if (onBeforeShizuku != null) {
                try {
                    onBeforeShizuku.run();
                } catch (Throwable t) {
                    Log.w(TAG, "Pre-Shizuku clipboard setup failed", t);
                }
            }
            if (invokeShizukuSetPrimaryClip(clip)) {
                Log.i(TAG, "Phone clipboard set via Shizuku (" + label + ")");
                return;
            }
            if (onFailure != null) onFailure.run();
            if (onUnavailable != null) onUnavailable.run();
        });
    }
    /**
     * Writes an image file to the phone clipboard via ClipFileProvider. Tries
     * direct ClipboardManager first, then Shizuku, and runs {@code onUnavailable}
     * when neither can apply it so the focus reader can take over.
     */
    public void setClipboardImage(java.io.File imageFile, String mimeType, Runnable onUnavailable) {
        if (imageFile == null || !imageFile.exists()) return;
        String safeName = sanitizeClipFileName(imageFile.getName());
        if (safeName == null) return;
        final String effectiveMime = (mimeType != null && !mimeType.isEmpty()) ? mimeType : "image/png";
        android.net.Uri contentUri = android.net.Uri.parse("content://" + ClipFileProvider.AUTHORITY + "/" + safeName);
        android.content.ClipDescription desc = new android.content.ClipDescription("Mac Image", new String[]{effectiveMime});
        ClipData clip = new ClipData(desc, new ClipData.Item(contentUri));
        // This app must own the clip: the clipboard service then hands the
        // ClipFileProvider URI grant to the pasting app. A shell-owned clip
        // leaves readers without a grant, so the image cannot be pasted.
        applyClipWithFallback(
                clip,
                "image (" + contentUri + ")",
                () -> context.grantUriPermission("com.android.shell", contentUri,
                        android.content.Intent.FLAG_GRANT_READ_URI_PERMISSION),
                null,
                onUnavailable);
    }
    public void setClipboardFileOrUri(java.io.File file, String mimeType) {
        if (file == null || !isAllowedSourceFile(file) || !file.exists()) return;
        try {
            String safeName = sanitizeClipFileName(file.getName());
            if (safeName == null) return;
            java.io.File dir = ClipImageServer.imageDir(context).getCanonicalFile();
            java.io.File dest = new java.io.File(dir, safeName).getCanonicalFile();
            if (!dest.getPath().startsWith(dir.getPath() + java.io.File.separator)) return;
            if (!file.getCanonicalPath().equals(dest.getPath())) {
                java.nio.file.Files.copy(file.toPath(), dest.toPath(), java.nio.file.StandardCopyOption.REPLACE_EXISTING);
            }
            setClipboardImage(dest, mimeType, null);
        } catch (Throwable t) {
            Log.e(TAG, "Error copying file to clip_images", t);
            setClipboardUri(android.net.Uri.fromFile(file), mimeType);
        }
    }
    private boolean isAllowedSourceFile(java.io.File file) {
        try {
            String canonical = file.getCanonicalPath();
            java.io.File[] roots = new java.io.File[]{
                    context.getFilesDir(),
                    context.getCacheDir(),
                    android.os.Environment.getExternalStorageDirectory()
            };
            for (java.io.File root : roots) {
                if (root == null) continue;
                String prefix = root.getCanonicalPath() + java.io.File.separator;
                if (canonical.startsWith(prefix)) return true;
            }
            return false;
        } catch (Throwable ignored) {
            return false;
        }
    }
    private static String sanitizeClipFileName(String raw) {
        if (raw == null || raw.isEmpty() || raw.contains("..") || raw.contains("/") || raw.contains("\\")) {
            return null;
        }
        return raw;
    }
    /**
     * Writes a Mac clip into the phone clipboard. Tries the app's own write
     * first, then Shizuku, and calls {@code onUnavailable} when neither can
     * apply it so the caller can fall back to the focus reader.
     */
    public void setClipboardText(String text, Runnable onUnavailable) {
        if (text == null || text.trim().isEmpty()) return;
        ClipData clip = ClipData.newPlainText("mac_ble_sync", text);
        ClipboardEchoGuard.get().markText(text);
        applyClipWithFallback(
                clip,
                text.length() + " chars",
                null,
                () -> ClipboardEchoGuard.get().clearTextIfMatches(text),
                onUnavailable);
    }
    public void ensureAppOpsPermissionAsync() {
        if (!isStarted || ioExecutor.isShutdown()) return;
        try {
            ioExecutor.execute(() -> {
                if (!isShizukuPermitted()) {
                    Log.w(TAG, "Shizuku not ready, cannot grant READ_CLIPBOARD appop yet");
                    return;
                }
                String pkg = context.getPackageName();
                Integer exit = ShizukuShell.exec(
                        "cmd appops set " + pkg + " READ_CLIPBOARD allow; cmd appops set " + pkg + " WRITE_CLIPBOARD allow");
                if (exit == null) {
                    Log.w(TAG, "Shizuku appops command timed out or failed");
                    return;
                }
                Log.i(TAG, "Granted READ_CLIPBOARD + WRITE_CLIPBOARD appops to " + pkg);
            });
        } catch (RejectedExecutionException ignored) {
        }
    }
    public ClipboardMonitor(Context context, ClipboardHistory history) {
        this.context = context;
        this.history = history;
        this.clipboardManager = (ClipboardManager) context.getSystemService(Context.CLIPBOARD_SERVICE);
        SharedPreferences prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE);
        this.syncClipboardImagesEnabled = prefs.getBoolean(KEY_SYNC_CLIPBOARD_IMAGES, true);
        this.autoSyncScreenshotsEnabled = this.syncClipboardImagesEnabled
                && prefs.getBoolean(KEY_AUTO_SYNC_SCREENSHOTS, false);
    }
}
