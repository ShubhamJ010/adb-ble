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
abstract class ClipboardMonitorState  {
    static final String TAG = "ClipboardMonitor";
    static final long DEBOUNCE_MS = 300;
    static final String PREFS_NAME = "adbble_prefs";
    static final String KEY_AUTO_SYNC_SCREENSHOTS = "auto_sync_screenshots";
    static final String KEY_SYNC_CLIPBOARD_IMAGES = "sync_clipboard_images";
    static final int MAX_SEEN_IDS = 100;
    Context context;
    ClipboardHistory history;
    ClipboardManager clipboardManager;
    final Handler handler = new Handler(Looper.getMainLooper());
    final ExecutorService ioExecutor = IdlePool.fixed(1);
    private final Set<Long> seenScreenshotIds = Collections.synchronizedSet(new LinkedHashSet<>());
    ContentObserver screenshotObserver;
    volatile long monitorStartTimeSec = 0;
    volatile String lastScreenshotSha256 = null;
    volatile boolean macConnected = false;
    volatile boolean autoSyncScreenshotsEnabled;
    volatile boolean syncClipboardImagesEnabled;
    OnClipboardChangeListener listener;
    OnImageChangeListener imageListener;
    volatile long lastClipTime = 0;
    volatile boolean isStarted = false;
    volatile Object shizukuClipboardService;
    volatile Object clipListenerProxy;
    volatile java.lang.reflect.Method getPrimaryClipMethod;
    volatile java.lang.reflect.Method cachedSetPrimaryClipMethod;
    final java.util.concurrent.atomic.AtomicBoolean hooking = new java.util.concurrent.atomic.AtomicBoolean(false);
    final java.util.concurrent.atomic.AtomicBoolean rehookRequested = new java.util.concurrent.atomic.AtomicBoolean(false);
    final AtomicInteger hookGeneration = new AtomicInteger(0);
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
    static final class ScreenshotCandidate {
        final long id;
        final String mimeType;
        final String displayName;
        ScreenshotCandidate(long id, String mimeType, String displayName) {
            this.id = id;
            this.mimeType = mimeType;
            this.displayName = displayName;
        }
    }
    static final class ScreenshotColumns {
        int id;
        int name;
        int mime;
        int data;
        int pending;
        int rel;
        int bucket;
    }
    void recordSeenScreenshotId(long id) {
        synchronized (seenScreenshotIds) {
            seenScreenshotIds.add(id);
            while (seenScreenshotIds.size() > MAX_SEEN_IDS) {
                Long oldest = seenScreenshotIds.iterator().next();
                seenScreenshotIds.remove(oldest);
            }
        }
    }
    boolean isScreenshotSeen(long id) {
        synchronized (seenScreenshotIds) {
            return seenScreenshotIds.contains(id);
        }
    }
}
