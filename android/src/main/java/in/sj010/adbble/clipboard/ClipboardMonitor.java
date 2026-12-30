package in.sj010.adbble.clipboard;

import android.content.Context;
import android.net.Uri;

import java.io.File;
import java.io.InputStream;

/**
 * Monitors Android primary clipboard changes and optional auto-sync screenshots.
 * Uses Shizuku to grant background READ_CLIPBOARD appop on Android 10+.
 */
public class ClipboardMonitor {
    public interface OnClipboardChangeListener {
        void onClipboardChanged(ClipItem item);
    }

    public interface OnImageChangeListener {
        void onImageChanged(File imageFile, long sizeBytes, String mimeType, String sha256,
                            int origin, String displayName);
    }

    public static final class StagedImage {
        public final File file;
        public final long sizeBytes;
        public final String sha256;

        public StagedImage(File file, long sizeBytes, String sha256) {
            this.file = file;
            this.sizeBytes = sizeBytes;
            this.sha256 = sha256;
        }
    }

    private final ClipboardMonitorState state;
    private final ClipboardMonitorPrivilegedBridge bridge;
    private final ClipboardMonitorContentReader contentReader;
    private final ClipboardMonitorHelpers helpers;
    private final ClipboardMonitorClipReader clipReader;
    private final ClipboardMonitorHookScheduler hookScheduler;
    private final ClipboardMonitorLifecycle lifecycle;
    private final ClipboardMonitorWriter writer;

    public ClipboardMonitor(Context context, ClipboardHistory history) {
        this.state = new ClipboardMonitorState(context, history);
        this.bridge = new ClipboardMonitorPrivilegedBridge(this.state);
        this.contentReader = new ClipboardMonitorContentReader(this.state, this.bridge);
        ClipboardMonitorScreenshotCursor cursor = new ClipboardMonitorScreenshotCursor(this.state);
        ClipboardMonitorScreenshotScanner scanner = new ClipboardMonitorScreenshotScanner(
                this.state, this.contentReader, cursor);
        this.helpers = new ClipboardMonitorHelpers(this.state, scanner);
        this.clipReader = new ClipboardMonitorClipReader(
                this.state, this.bridge, this.contentReader, this.helpers);
        this.hookScheduler = new ClipboardMonitorHookScheduler(
                this.state, this.bridge, this.clipReader);
        this.lifecycle = new ClipboardMonitorLifecycle(
                this.state, this.bridge, this.contentReader, this.helpers, this.clipReader, this.hookScheduler);
        this.writer = new ClipboardMonitorWriter(this.state, this.lifecycle);
    }

    public static String resolveImageMimeIfImage(Context context, Uri uri, String hintMime) {
        return ClipboardMonitorHelpers.resolveImageMimeIfImage(context, uri, hintMime);
    }

    public static String resolveImageMime(Context context, android.content.ClipDescription desc, Uri uri) {
        return ClipboardMonitorHelpers.resolveImageMime(context, desc, uri);
    }

    public void setListener(OnClipboardChangeListener listener) { state.listener = listener; }
    public void setImageListener(OnImageChangeListener listener) { state.imageListener = listener; }
    public boolean isPrivilegedReadReady() { return bridge.isPrivilegedReadReady(); }
    public void resetPrivilegedHook() { bridge.resetPrivilegedHook(); }
    public boolean isAutoSyncScreenshotsEnabled() { return helpers.isAutoSyncScreenshotsEnabled(); }
    public boolean refreshNowSync() { return clipReader.refreshNowSync(); }
    public boolean isSyncClipboardImagesEnabled() { return clipReader.isSyncClipboardImagesEnabled(); }
    public void hookPrivileged() { hookScheduler.hookPrivileged(); }
    public void setLastPushedFromMacSha256(String sha256) { hookScheduler.setLastPushedFromMacSha256(sha256); }
    public void start() { lifecycle.start(); }
    public void stop() { lifecycle.stop(); }
    public void setMacConnected(boolean connected) { lifecycle.setMacConnected(connected); }
    public void setSyncClipboardImages(boolean enabled) { lifecycle.setSyncClipboardImages(enabled); }
    public void setAutoSyncScreenshots(boolean enabled) { lifecycle.setAutoSyncScreenshots(enabled); }
    public StagedImage stageImageInput(InputStream openedStream, Uri fallbackUri, String mimeType) {
        return lifecycle.stageImageInput(openedStream, fallbackUri, mimeType);
    }

    public void setClipboardUri(Uri uri, String mimeType) { writer.setClipboardUri(uri, mimeType); }
    public void setClipboardImage(File imageFile, String mimeType, Runnable onUnavailable) {
        writer.setClipboardImage(imageFile, mimeType, onUnavailable);
    }
    public void setClipboardFileOrUri(File file, String mimeType) { writer.setClipboardFileOrUri(file, mimeType); }
    public void setClipboardText(String text, Runnable onUnavailable) { writer.setClipboardText(text, onUnavailable); }
    public void ensureAppOpsPermissionAsync() { writer.ensureAppOpsPermissionAsync(); }
}
