package in.sj010.adbble.clipboard;

import in.sj010.adbble.IdlePool;

import android.content.ClipboardManager;
import android.content.Context;
import android.content.SharedPreferences;
import android.database.ContentObserver;
import android.os.Handler;
import android.os.Looper;

import java.io.File;
import java.util.Collections;
import java.util.LinkedHashSet;
import java.util.Set;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.atomic.AtomicInteger;

final class ClipboardMonitorState {
    static final String TAG = "ClipboardMonitor";
    static final long DEBOUNCE_MS = 300;
    static final String PREFS_NAME = "adbble_prefs";
    static final String KEY_AUTO_SYNC_SCREENSHOTS = "auto_sync_screenshots";
    static final String KEY_SYNC_CLIPBOARD_IMAGES = "sync_clipboard_images";
    static final int MAX_SEEN_IDS = 100;
    final Context context;
    final ClipboardHistory history;
    final ClipboardManager clipboardManager;
    final Handler handler = new Handler(Looper.getMainLooper());
    final ExecutorService ioExecutor = IdlePool.fixed(1);
    private final Set<Long> seenScreenshotIds = Collections.synchronizedSet(new LinkedHashSet<>());
    ContentObserver screenshotObserver;
    volatile long monitorStartTimeSec = 0;
    volatile String lastScreenshotSha256 = null;
    volatile boolean macConnected = false;
    volatile boolean autoSyncScreenshotsEnabled;
    volatile boolean syncClipboardImagesEnabled;
    ClipboardMonitor.OnClipboardChangeListener listener;
    ClipboardMonitor.OnImageChangeListener imageListener;
    volatile long lastClipTime = 0;
    volatile boolean isStarted = false;
    volatile Object shizukuClipboardService;
    volatile Object clipListenerProxy;
    volatile java.lang.reflect.Method getPrimaryClipMethod;
    volatile java.lang.reflect.Method cachedSetPrimaryClipMethod;
    final java.util.concurrent.atomic.AtomicBoolean hooking = new java.util.concurrent.atomic.AtomicBoolean(false);
    final java.util.concurrent.atomic.AtomicBoolean rehookRequested = new java.util.concurrent.atomic.AtomicBoolean(false);
    final AtomicInteger hookGeneration = new AtomicInteger(0);

    ClipboardMonitorState(Context context, ClipboardHistory history) {
        this.context = context;
        this.history = history;
        this.clipboardManager = (ClipboardManager) context.getSystemService(Context.CLIPBOARD_SERVICE);
        SharedPreferences prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE);
        this.syncClipboardImagesEnabled = prefs.getBoolean(KEY_SYNC_CLIPBOARD_IMAGES, true);
        this.autoSyncScreenshotsEnabled = this.syncClipboardImagesEnabled
                && prefs.getBoolean(KEY_AUTO_SYNC_SCREENSHOTS, false);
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
