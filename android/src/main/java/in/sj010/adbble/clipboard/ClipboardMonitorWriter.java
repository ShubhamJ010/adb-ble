package in.sj010.adbble.clipboard;

import in.sj010.adbble.adb.ShizukuShell;
import in.sj010.adbble.provider.ClipFileProvider;
import in.sj010.adbble.transfer.ClipImageServer;

import android.content.ClipData;
import android.net.Uri;
import android.util.Log;

import java.io.File;
import java.util.concurrent.RejectedExecutionException;

/** Phone clipboard writes: direct ClipboardManager, Shizuku fallback, and appops. */
final class ClipboardMonitorWriter {
    private final ClipboardMonitorState state;
    private final ClipboardMonitorLifecycle lifecycle;

    ClipboardMonitorWriter(ClipboardMonitorState state, ClipboardMonitorLifecycle lifecycle) {
        this.state = state;
        this.lifecycle = lifecycle;
    }

    void setClipboardUri(Uri uri, String mimeType) {
        if (uri == null) return;
        final String effectiveMime = (mimeType != null) ? mimeType : "image/jpeg";
        state.ioExecutor.execute(() -> {
            android.content.ClipDescription desc = new android.content.ClipDescription("Image", new String[]{effectiveMime});
            ClipData clip = new ClipData(desc, new ClipData.Item(uri));
            if (lifecycle.invokeShizukuSetPrimaryClip(clip)) {
                Log.i(ClipboardMonitorState.TAG, "Phone clipboard successfully set with URI via Shizuku shell! (" + uri + ")");
            }
        });
    }
    void applyClipWithFallback(ClipData clip, String label, Runnable onBeforeShizuku,
                               Runnable onFailure, Runnable onUnavailable) {
        state.ioExecutor.execute(() -> {
            // A background write is refused unless WRITE_CLIPBOARD is allowed;
            // when it lands the clip stays ours, so try it before Shizuku.
            if (state.clipboardManager != null) {
                try {
                    state.clipboardManager.setPrimaryClip(clip);
                    Log.i(ClipboardMonitorState.TAG, "Phone clipboard set directly (" + label + ")");
                    return;
                } catch (Throwable t) {
                    Log.d(ClipboardMonitorState.TAG, "Direct clipboard write refused, trying Shizuku");
                }
            }
            if (onBeforeShizuku != null) {
                try {
                    onBeforeShizuku.run();
                } catch (Throwable t) {
                    Log.w(ClipboardMonitorState.TAG, "Pre-Shizuku clipboard setup failed", t);
                }
            }
            if (lifecycle.invokeShizukuSetPrimaryClip(clip)) {
                Log.i(ClipboardMonitorState.TAG, "Phone clipboard set via Shizuku (" + label + ")");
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
    void setClipboardImage(File imageFile, String mimeType, Runnable onUnavailable) {
        if (imageFile == null || !imageFile.exists()) return;
        String safeName = sanitizeClipFileName(imageFile.getName());
        if (safeName == null) return;
        final String effectiveMime = (mimeType != null && !mimeType.isEmpty()) ? mimeType : "image/png";
        Uri contentUri = Uri.parse("content://" + ClipFileProvider.AUTHORITY + "/" + safeName);
        android.content.ClipDescription desc = new android.content.ClipDescription("Mac Image", new String[]{effectiveMime});
        ClipData clip = new ClipData(desc, new ClipData.Item(contentUri));
        // This app must own the clip: the clipboard service then hands the
        // ClipFileProvider URI grant to the pasting app. A shell-owned clip
        // leaves readers without a grant, so the image cannot be pasted.
        applyClipWithFallback(
                clip,
                "image (" + contentUri + ")",
                () -> state.context.grantUriPermission("com.android.shell", contentUri,
                        android.content.Intent.FLAG_GRANT_READ_URI_PERMISSION),
                null,
                onUnavailable);
    }
    void setClipboardFileOrUri(File file, String mimeType) {
        if (file == null || !isAllowedSourceFile(file) || !file.exists()) return;
        try {
            String safeName = sanitizeClipFileName(file.getName());
            if (safeName == null) return;
            File dir = ClipImageServer.imageDir(state.context).getCanonicalFile();
            File dest = new File(dir, safeName).getCanonicalFile();
            if (!dest.getPath().startsWith(dir.getPath() + File.separator)) return;
            if (!file.getCanonicalPath().equals(dest.getPath())) {
                java.nio.file.Files.copy(file.toPath(), dest.toPath(), java.nio.file.StandardCopyOption.REPLACE_EXISTING);
            }
            setClipboardImage(dest, mimeType, null);
        } catch (Throwable t) {
            Log.e(ClipboardMonitorState.TAG, "Error copying file to clip_images", t);
            setClipboardUri(Uri.fromFile(file), mimeType);
        }
    }
    private boolean isAllowedSourceFile(File file) {
        try {
            String canonical = file.getCanonicalPath();
            File[] roots = new File[]{
                    state.context.getFilesDir(),
                    state.context.getCacheDir(),
                    android.os.Environment.getExternalStorageDirectory()
            };
            for (File root : roots) {
                if (root == null) continue;
                String prefix = root.getCanonicalPath() + File.separator;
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
    void setClipboardText(String text, Runnable onUnavailable) {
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
    void ensureAppOpsPermissionAsync() {
        if (!state.isStarted || state.ioExecutor.isShutdown()) return;
        try {
            state.ioExecutor.execute(() -> {
                if (!ClipboardMonitorHelpers.isShizukuPermitted()) {
                    Log.w(ClipboardMonitorState.TAG, "Shizuku not ready, cannot grant READ_CLIPBOARD appop yet");
                    return;
                }
                String pkg = state.context.getPackageName();
                Integer exit = ShizukuShell.exec(
                        "cmd appops set " + pkg + " READ_CLIPBOARD allow; cmd appops set " + pkg + " WRITE_CLIPBOARD allow");
                if (exit == null) {
                    Log.w(ClipboardMonitorState.TAG, "Shizuku appops command timed out or failed");
                    return;
                }
                Log.i(ClipboardMonitorState.TAG, "Granted READ_CLIPBOARD + WRITE_CLIPBOARD appops to " + pkg);
            });
        } catch (RejectedExecutionException ignored) {
        }
    }
}
