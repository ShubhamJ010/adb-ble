package in.sj010.adbble.clipboard;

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
public class ClipboardMonitor {
    private static final String TAG = "ClipboardMonitor";
    private static final long DEBOUNCE_MS = 300;
    private static final String PREFS_NAME = "adbble_prefs";
    private static final String KEY_AUTO_SYNC_SCREENSHOTS = "auto_sync_screenshots";
    private static final String KEY_SYNC_CLIPBOARD_IMAGES = "sync_clipboard_images";
    private static final int MAX_SEEN_IDS = 100;

    public interface OnClipboardChangeListener {
        void onClipboardChanged(ClipItem item);
    }

    public interface OnImageChangeListener {
        void onImageChanged(File imageFile, long sizeBytes, String mimeType, String sha256,
                            int origin, String displayName);
    }

    private final Context context;
    private final ClipboardHistory history;
    private final ClipboardManager clipboardManager;
    private final Handler handler = new Handler(Looper.getMainLooper());
    private final ExecutorService ioExecutor = IdlePool.fixed(1);
    private final Runnable screenshotCheckRunnable = () -> ioExecutor.execute(this::checkRecentScreenshots);
    private final Set<Long> seenScreenshotIds = Collections.synchronizedSet(new LinkedHashSet<>());
    private ContentObserver screenshotObserver;
    private volatile long monitorStartTimeSec = 0;
    private volatile String lastScreenshotSha256 = null;
    private volatile boolean macConnected = false;
    private volatile boolean autoSyncScreenshotsEnabled;
    private volatile boolean syncClipboardImagesEnabled;

    private OnClipboardChangeListener listener;
    private OnImageChangeListener imageListener;
    private volatile long lastClipTime = 0;
    private boolean isStarted = false;

    public ClipboardMonitor(Context context, ClipboardHistory history) {
        this.context = context;
        this.history = history;
        this.clipboardManager = (ClipboardManager) context.getSystemService(Context.CLIPBOARD_SERVICE);
        SharedPreferences prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE);
        this.syncClipboardImagesEnabled = prefs.getBoolean(KEY_SYNC_CLIPBOARD_IMAGES, true);
        this.autoSyncScreenshotsEnabled = this.syncClipboardImagesEnabled
                && prefs.getBoolean(KEY_AUTO_SYNC_SCREENSHOTS, false);
    }

    public void setListener(OnClipboardChangeListener listener) {
        this.listener = listener;
    }

    public void setImageListener(OnImageChangeListener listener) {
        this.imageListener = listener;
    }

    private volatile Object shizukuClipboardService;
    private volatile Object clipListenerProxy;
    private volatile java.lang.reflect.Method getPrimaryClipMethod;
    private volatile java.lang.reflect.Method cachedSetPrimaryClipMethod;
    private final java.util.concurrent.atomic.AtomicBoolean hooking = new java.util.concurrent.atomic.AtomicBoolean(false);
    private final java.util.concurrent.atomic.AtomicBoolean rehookRequested = new java.util.concurrent.atomic.AtomicBoolean(false);
    private final AtomicInteger hookGeneration = new AtomicInteger(0);

    /** True when the privileged (Shizuku) clipboard path can serve a pull. */
    public boolean isPrivilegedReadReady() {
        return shizukuClipboardService != null && getPrimaryClipMethod != null;
    }

    /** Clears cached Shizuku binder references so dead binders can re-hook. */
    public void resetPrivilegedHook() {
        hookGeneration.incrementAndGet();
        shizukuClipboardService = null;
        clipListenerProxy = null;
        getPrimaryClipMethod = null;
        cachedSetPrimaryClipMethod = null;
    }

    /** Removes the Shizuku clipboard listener; async avoids binder work on BLE callbacks. */
    private void unhookPrivileged() {
        final Object svc = shizukuClipboardService;
        final Object proxy = clipListenerProxy;
        resetPrivilegedHook();
        if (svc == null || proxy == null) return;
        try {
            ioExecutor.execute(() -> removeClipboardListener(svc, proxy));
        } catch (RejectedExecutionException ignored) {
        }
    }

    private static void removeClipboardListener(Object svc, Object proxy) {
        if (svc == null || proxy == null) return;
        try {
            Class<?> iface = clipboardInterface(svc);
            if (iface == null) return;
            for (java.lang.reflect.Method m : iface.getDeclaredMethods()) {
                if (!"removePrimaryClipChangedListener".equals(m.getName())) continue;
                Class<?>[] pTypes = m.getParameterTypes();
                if (pTypes.length == 0) continue;
                Object[] args = new Object[pTypes.length];
                args[0] = proxy;
                if (pTypes.length > 1) args[1] = "com.android.shell";
                if (pTypes.length > 2) args[2] = null; // attributionTag
                if (pTypes.length > 3) args[3] = 0;    // userId
                if (pTypes.length > 4) args[4] = 0;    // deviceId
                m.invoke(svc, args);
                Log.i(TAG, "Unregistered IOnPrimaryClipChangedListener via Shizuku Shell");
                break;
            }
        } catch (Throwable t) {
            Log.w(TAG, "Failed removing Shizuku clipboard listener", t);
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

    /** Resolves a concrete image MIME type from clip metadata or URI, or null if not an image. */
    public static String resolveImageMime(Context context, android.content.ClipDescription desc, Uri uri) {
        if (desc != null && desc.hasMimeType("image/*")) {
            for (int i = 0; i < desc.getMimeTypeCount(); i++) {
                String m = desc.getMimeType(i);
                if (isConcreteImageMime(m)) {
                    return m;
                }
            }
            String resolved = resolveImageMimeIfImage(context, uri, null);
            return resolved != null ? resolved : "image/png";
        }
        return uri != null ? resolveImageMimeIfImage(context, uri, null) : null;
    }

    public static String resolveImageMimeIfImage(Context context, Uri uri, String hintMime) {
        if (isConcreteImageMime(hintMime)) {
            return hintMime;
        }
        if (uri == null) return null;
        String scheme = uri.getScheme();
        if ("content".equalsIgnoreCase(scheme) || "file".equalsIgnoreCase(scheme)) {
            if (context != null) {
                try {
                    String type = context.getContentResolver().getType(uri);
                    if (isConcreteImageMime(type)) {
                        return type;
                    }
                } catch (Throwable ignored) {}
            }
            String path = uri.getPath();
            if (path != null) {
                String lower = path.toLowerCase(Locale.US);
                if (lower.endsWith(".jpg") || lower.endsWith(".jpeg")) return "image/jpeg";
                if (lower.endsWith(".png")) return "image/png";
                if (lower.endsWith(".webp")) return "image/webp";
            }
        }
        return null;
    }

    private static boolean isConcreteImageMime(String mime) {
        return mime != null && mime.startsWith("image/") && !"image/*".equals(mime);
    }

    public synchronized void start() {
        if (isStarted) return;
        isStarted = true;
        // Connection-gated: the Shizuku clipboard listener is not installed
        // while the Mac is away, so copies on the phone stay local and cheap.
        if (macConnected) hookPrivileged();
        syncScreenshotObserver();
        Log.i(TAG, "Clipboard monitor started (autoSyncScreenshots=" + isAutoSyncScreenshotsEnabled() + ")");
    }

    /**
     * (Re)binds the Shizuku clipboard service. Safe to call again: Shizuku may
     * appear, or be granted, after the service started.
     */
    public void hookPrivileged() {
        if (!isStarted || isPrivilegedReadReady() || ioExecutor.isShutdown()) return;
        if (!hooking.compareAndSet(false, true)) {
            rehookRequested.set(true);
            return;
        }
        final int gen = hookGeneration.get();
        try {
            ioExecutor.execute(() -> {
                try {
                    if (!isStarted || hookGeneration.get() != gen || !macConnected) return;
                    if (!isShizukuPermitted()) {
                        Log.i(TAG, "Shizuku not ready/permitted, skipping background clipboard hook");
                        return;
                    }
                    android.os.IBinder baseBinder = rikka.shizuku.SystemServiceHelper.getSystemService("clipboard");
                    if (baseBinder == null) {
                        Log.e(TAG, "Clipboard base binder null");
                        return;
                    }

                    Class<?> stubClass = Class.forName("android.content.IClipboard$Stub", true, Context.class.getClassLoader());
                    java.lang.reflect.Method asInterface = stubClass.getMethod("asInterface", android.os.IBinder.class);
                    Object svc = asInterface.invoke(null, new rikka.shizuku.ShizukuBinderWrapper(baseBinder));
                    Log.i(TAG, "Created shizukuClipboardService: " + svc);

                    Class<?> iface = clipboardInterface(svc);
                    if (iface == null) {
                        Log.e(TAG, "IClipboard interface not found");
                        return;
                    }
                    java.lang.reflect.Method readMethod = findMethod(iface, "getPrimaryClip");

                    // Register listener via Shizuku shell identity
                    Class<?> listenerIface = Class.forName("android.content.IOnPrimaryClipChangedListener", true, Context.class.getClassLoader());
                    android.os.Binder stubBinder = new android.os.Binder() {
                        @Override
                        protected boolean onTransact(int code, android.os.Parcel data, android.os.Parcel reply, int flags) throws android.os.RemoteException {
                            if (code == 1) { // TRANSACTION_dispatchPrimaryClipChanged
                                data.enforceInterface("android.content.IOnPrimaryClipChangedListener");
                                scheduleClipboardCheck();
                                return true;
                            }
                            return super.onTransact(code, data, reply, flags);
                        }
                    };

                    Object listenerProxy = java.lang.reflect.Proxy.newProxyInstance(
                            listenerIface.getClassLoader(),
                            new Class<?>[]{listenerIface},
                            (proxy, method, methodArgs) -> {
                                if ("asBinder".equals(method.getName())) {
                                    return stubBinder;
                                }
                                if ("dispatchPrimaryClipChanged".equals(method.getName())) {
                                    scheduleClipboardCheck();
                                    return null;
                                }
                                return null;
                            }
                    );

                    for (java.lang.reflect.Method m : iface.getDeclaredMethods()) {
                        if ("addPrimaryClipChangedListener".equals(m.getName())) {
                            Class<?>[] pTypes = m.getParameterTypes();
                            Object[] invokeArgs = new Object[pTypes.length];
                            invokeArgs[0] = listenerProxy;
                            if (pTypes.length > 1) invokeArgs[1] = "com.android.shell";
                            if (pTypes.length > 2) invokeArgs[2] = null; // attributionTag
                            if (pTypes.length > 3) invokeArgs[3] = 0;    // userId
                            if (pTypes.length > 4) invokeArgs[4] = 0;    // deviceId
                            m.invoke(svc, invokeArgs);
                            clipListenerProxy = listenerProxy;
                            Log.i(TAG, "Registered IOnPrimaryClipChangedListener via Shizuku Shell!");
                            break;
                        }
                    }

                    synchronized (ClipboardMonitor.this) {
                        if (!isStarted || hookGeneration.get() != gen || !macConnected || !Shizuku.pingBinder()) {
                            removeClipboardListener(svc, listenerProxy);
                            if (clipListenerProxy == listenerProxy) clipListenerProxy = null;
                            Log.i(TAG, "Discarding stale Shizuku clipboard hook (died, stopped, or disconnected mid-hook)");
                            return;
                        }
                        getPrimaryClipMethod = readMethod;
                        shizukuClipboardService = svc;
                    }

                    // Read current initial clip off the main looper
                    scheduleClipboardCheck();
                } catch (Throwable t) {
                    resetPrivilegedHook();
                    Log.e(TAG, "Failed hooking clipboard with Shizuku", t);
                } finally {
                    hooking.set(false);
                    if (rehookRequested.getAndSet(false)
                            && isStarted && macConnected && !isPrivilegedReadReady()) {
                        hookPrivileged();
                    }
                }
            });
        } catch (RejectedExecutionException ignored) {
            hooking.set(false);
        }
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

    private void syncScreenshotObserver() {
        if (macConnected && autoSyncScreenshotsEnabled) {
            registerScreenshotObserver();
        } else {
            unregisterScreenshotObserver();
        }
    }

    private void scheduleClipboardCheck() {
        if (!isStarted || !macConnected || ioExecutor.isShutdown()) return;
        try {
            ioExecutor.execute(() -> checkAndReadClipboardViaShizuku(false));
        } catch (RejectedExecutionException ignored) {
        }
    }

    public boolean isAutoSyncScreenshotsEnabled() {
        return autoSyncScreenshotsEnabled;
    }

    public boolean isSyncClipboardImagesEnabled() {
        return syncClipboardImagesEnabled;
    }

    public void setSyncClipboardImages(boolean enabled) {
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

    private void registerScreenshotObserver() {
        handler.post(() -> {
            if (screenshotObserver != null) return;
            monitorStartTimeSec = System.currentTimeMillis() / 1000L;
            screenshotObserver = new ContentObserver(handler) {
                @Override
                public void onChange(boolean selfChange) {
                    onChange(selfChange, null);
                }

                @Override
                public void onChange(boolean selfChange, Uri uri) {
                    handler.removeCallbacks(screenshotCheckRunnable);
                    handler.postDelayed(screenshotCheckRunnable, DEBOUNCE_MS);
                }
            };
            try {
                context.getContentResolver().registerContentObserver(
                        MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                        true,
                        screenshotObserver
                );
                Log.i(TAG, "Registered MediaStore screenshot observer (OEM=" + Build.MANUFACTURER + ")");
            } catch (Throwable t) {
                Log.e(TAG, "Failed registering screenshot observer", t);
                screenshotObserver = null;
            }
        });
    }

    private void unregisterScreenshotObserver() {
        handler.post(() -> {
            handler.removeCallbacks(screenshotCheckRunnable);
            if (screenshotObserver != null) {
                try {
                    context.getContentResolver().unregisterContentObserver(screenshotObserver);
                } catch (Throwable ignored) {}
                screenshotObserver = null;
                Log.i(TAG, "Unregistered MediaStore screenshot observer");
            }
        });
    }

    private static final class ScreenshotCandidate {
        final long id;
        final String mimeType;
        final String displayName;
        ScreenshotCandidate(long id, String mimeType, String displayName) {
            this.id = id;
            this.mimeType = mimeType;
            this.displayName = displayName;
        }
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

    private Cursor queryRecentScreenshotsCursor(String[] projection, long sinceSec) {
        String selection = MediaStore.Images.Media.DATE_ADDED + " >= ?";
        String[] args = new String[]{String.valueOf(sinceSec)};
        String baseSort = MediaStore.Images.Media.DATE_ADDED + " DESC, " + MediaStore.Images.Media._ID + " DESC";
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            Bundle queryArgs = new Bundle();
            queryArgs.putString(android.content.ContentResolver.QUERY_ARG_SQL_SELECTION, selection);
            queryArgs.putStringArray(android.content.ContentResolver.QUERY_ARG_SQL_SELECTION_ARGS, args);
            queryArgs.putString(android.content.ContentResolver.QUERY_ARG_SQL_SORT_ORDER, baseSort);
            queryArgs.putInt(android.content.ContentResolver.QUERY_ARG_SQL_LIMIT, 5);
            return context.getContentResolver().query(
                    MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                    projection,
                    queryArgs,
                    null
            );
        }
        return context.getContentResolver().query(
                MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                projection,
                selection,
                args,
                baseSort + " LIMIT 5"
        );
    }

    private void checkRecentScreenshots() {
        if (!macConnected || !autoSyncScreenshotsEnabled) return;
        long sinceSec = Math.max(0L, monitorStartTimeSec - 2L);

        List<String> proj = new ArrayList<>(Arrays.asList(
                MediaStore.Images.Media._ID,
                MediaStore.Images.Media.DISPLAY_NAME,
                MediaStore.Images.Media.MIME_TYPE,
                MediaStore.Images.Media.DATE_ADDED,
                MediaStore.Images.Media.DATA
        ));
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            proj.add(MediaStore.Images.Media.IS_PENDING);
            proj.add(MediaStore.Images.Media.RELATIVE_PATH);
            proj.add(MediaStore.Images.Media.BUCKET_DISPLAY_NAME);
        }

        List<ScreenshotCandidate> candidates = new ArrayList<>();
        try (Cursor cursor = queryRecentScreenshotsCursor(proj.toArray(new String[0]), sinceSec)) {
            if (cursor == null) return;
            int idCol = cursor.getColumnIndex(MediaStore.Images.Media._ID);
            int nameCol = cursor.getColumnIndex(MediaStore.Images.Media.DISPLAY_NAME);
            int mimeCol = cursor.getColumnIndex(MediaStore.Images.Media.MIME_TYPE);
            int dataCol = cursor.getColumnIndex(MediaStore.Images.Media.DATA);
            int pendingCol = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q ? cursor.getColumnIndex(MediaStore.Images.Media.IS_PENDING) : -1;
            int relCol = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q ? cursor.getColumnIndex(MediaStore.Images.Media.RELATIVE_PATH) : -1;
            int bucketCol = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q ? cursor.getColumnIndex(MediaStore.Images.Media.BUCKET_DISPLAY_NAME) : -1;

            int checked = 0;
            while (cursor.moveToNext() && checked < 5) {
                checked++;
                long id = idCol >= 0 ? cursor.getLong(idCol) : -1L;
                if (id < 0 || seenScreenshotIds.contains(id)) continue;

                int isPending = pendingCol >= 0 ? cursor.getInt(pendingCol) : 0;
                String displayName = nameCol >= 0 ? cursor.getString(nameCol) : "";
                if (isPending == 1 || (displayName != null && displayName.startsWith(".pending-"))) {
                    continue;
                }

                String relPath = relCol >= 0 ? cursor.getString(relCol) : null;
                String dataPath = dataCol >= 0 ? cursor.getString(dataCol) : null;
                String bucket = bucketCol >= 0 ? cursor.getString(bucketCol) : null;
                if (!isOemScreenshot(relPath, dataPath, bucket, displayName)) {
                    continue;
                }

                String mime = mimeCol >= 0 ? cursor.getString(mimeCol) : "image/png";
                if (mime == null || !mime.startsWith("image/")) mime = "image/png";
                candidates.add(new ScreenshotCandidate(id, mime, displayName));
            }
        } catch (Throwable t) {
            Log.w(TAG, "Failed querying MediaStore screenshots", t);
            return;
        }

        // Process oldest unseen -> newest unseen so rapid bursts arrive in order (Y -> Z).
        for (int i = candidates.size() - 1; i >= 0; i--) {
            ScreenshotCandidate cand = candidates.get(i);
            Uri uri = ContentUris.withAppendedId(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, cand.id);
            StagedImage staged = streamUriToClipFile(uri, cand.mimeType);
            if (staged == null) {
                continue;
            }
            recordSeenScreenshotId(cand.id);
            if (ClipboardEchoGuard.get().isRecentSha(staged.sha256) || staged.sha256.equalsIgnoreCase(lastScreenshotSha256)) {
                //noinspection ResultOfMethodCallIgnored
                staged.file.delete();
                continue;
            }
            lastScreenshotSha256 = staged.sha256;
            Log.i(TAG, "New OEM screenshot captured (" + cand.displayName + ", " + staged.sizeBytes
                    + " bytes, sha=" + staged.sha256.substring(0, Math.min(8, staged.sha256.length())) + ")");
            if (imageListener != null) {
                imageListener.onImageChanged(staged.file, staged.sizeBytes, cand.mimeType,
                        staged.sha256, ClipItem.ORIGIN_SCREENSHOT, cand.displayName);
            }
        }
    }

    private void recordSeenScreenshotId(long id) {
        synchronized (seenScreenshotIds) {
            seenScreenshotIds.add(id);
            while (seenScreenshotIds.size() > MAX_SEEN_IDS) {
                Long oldest = seenScreenshotIds.iterator().next();
                seenScreenshotIds.remove(oldest);
            }
        }
    }

    private static boolean isOemScreenshot(String relativePath, String dataPath, String bucketName, String displayName) {
        String rel = relativePath != null ? relativePath.replace('\\', '/').toLowerCase(Locale.US) : "";
        String data = dataPath != null ? dataPath.replace('\\', '/').toLowerCase(Locale.US) : "";
        String bucket = bucketName != null ? bucketName.trim().toLowerCase(Locale.US) : "";
        String name = displayName != null ? displayName.trim().toLowerCase(Locale.US) : "";

        if (name.startsWith(".pending-") || rel.contains("download") || data.contains("/download/")) {
            return false;
        }

        String sysDir = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q
                ? Environment.DIRECTORY_SCREENSHOTS.toLowerCase(Locale.US)
                : "screenshots";
        if ("screenshots".equals(bucket) || bucket.equals(sysDir)) {
            return true;
        }

        for (String folder : oemScreenshotFolders()) {
            if (rel.contains(folder) || data.contains("/" + folder)) {
                return true;
            }
        }

        boolean inMediaRoot = rel.startsWith("pictures/") || rel.startsWith("dcim/")
                || data.contains("/pictures/") || data.contains("/dcim/");
        return inMediaRoot && name.startsWith("screenshot_");
    }

    private static String[] oemScreenshotFolders() {
        String mfr = Build.MANUFACTURER != null ? Build.MANUFACTURER.toLowerCase(Locale.US) : "";
        if (mfr.contains("samsung") || mfr.contains("xiaomi") || mfr.contains("redmi") || mfr.contains("poco")) {
            return new String[]{"dcim/screenshots", "pictures/screenshots"};
        }
        if (mfr.contains("vivo") || mfr.contains("iqoo")) {
            return new String[]{"dcim/screenshots", "pictures/screenshots", "screenshots/"};
        }
        return new String[]{"pictures/screenshots", "dcim/screenshots"};
    }

    public void setLastPushedFromMacSha256(String sha256) {
        ClipboardEchoGuard.get().markSha256(sha256);
    }

    /** The `IClipboard` interface exposed by a Shizuku clipboard binder, if valid. */
    private static Class<?> clipboardInterface(Object svc) {
        if (svc == null) return null;
        for (Class<?> c : svc.getClass().getInterfaces()) {
            if (c.getName().contains("IClipboard")) {
                return c;
            }
        }
        return null;
    }

    private static boolean isShizukuPermitted() {
        try {
            return Shizuku.pingBinder()
                    && Shizuku.checkSelfPermission() == PackageManager.PERMISSION_GRANTED;
        } catch (Throwable t) {
            return false;
        }
    }

    private static java.lang.reflect.Method findMethod(Class<?> iface, String name) {
        for (java.lang.reflect.Method m : iface.getDeclaredMethods()) {
            if (name.equals(m.getName())) {
                return m;
            }
        }
        return null;
    }

    private boolean checkAndReadClipboardViaShizuku(boolean force) {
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
            Class<?>[] pTypes = readMethod.getParameterTypes();
            Object[] args = new Object[pTypes.length];
            args[0] = "com.android.shell";
            if (pTypes.length > 1) args[1] = null; // attributionTag
            if (pTypes.length > 2) args[2] = 0;    // userId
            if (pTypes.length > 3) args[3] = 0;    // deviceId

            ClipData clip = (ClipData) readMethod.invoke(svc, args);
            if (clip == null || clip.getItemCount() == 0) {
                Log.i(TAG, "Primary clip is null or empty");
                return true;
            }
            android.content.ClipDescription desc = clip.getDescription();
            ClipData.Item item = clip.getItemAt(0);
            android.net.Uri uri = item != null ? item.getUri() : null;
            Log.i(TAG, "Primary clip check: mimeCount=" + (desc != null ? desc.getMimeTypeCount() : 0)
                    + (desc != null && desc.getMimeTypeCount() > 0 ? " firstMime=" + desc.getMimeType(0) : "")
                    + " uri=" + uri + " hasText=" + (item != null && item.getText() != null));

            String mimeType = resolveImageMime(context, desc, uri);
            if (mimeType != null && uri != null) {
                if (!macConnected) {
                    Log.d(TAG, "Clipboard image ignored (Mac disconnected)");
                    return true;
                }
                if (!syncClipboardImagesEnabled) {
                    Log.i(TAG, "Clipboard image ignored (sync_clipboard_images is off)");
                    return true;
                }
                StagedImage staged = streamUriToClipFile(uri, mimeType);
                if (staged != null) {
                    if (ClipboardEchoGuard.get().consumeShaEcho(staged.sha256)) {
                        //noinspection ResultOfMethodCallIgnored
                        staged.file.delete();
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
            }

            CharSequence text = item != null ? item.coerceToText(context) : null;
            if (text != null && text.length() > 0) {
                String str = text.toString();
                // Only the change right after a Mac push can be that push's echo.
                if (ClipboardEchoGuard.get().consumeTextEcho(str)) {
                    Log.i(TAG, "Skipping echo of clip pushed from Mac");
                    return true;
                }
                ClipItem pushed = history.pushText(str, ClipItem.ORIGIN_PHONE_COPY, null);
                if (pushed != null) {
                    Log.i(TAG, "New clip captured via Shizuku (" + str.length() + " chars): " +
                            (str.length() > 30 ? str.substring(0, 30) + "..." : str));
                    if (!force && listener != null) {
                        listener.onClipboardChanged(pushed);
                    }
                }
            }
            return true;
        } catch (Throwable t) {
            if (isDeadBinder(t)) resetPrivilegedHook();
            Log.e(TAG, "Error reading clipboard via Shizuku", t);
            return false;
        }
    }

    private static boolean isDeadBinder(Throwable t) {
        for (Throwable cur = t; cur != null; cur = cur.getCause()) {
            if (cur instanceof android.os.DeadObjectException
                    || cur instanceof android.os.RemoteException) {
                return true;
            }
        }
        try {
            return !Shizuku.pingBinder();
        } catch (Throwable ignored) {
            return true;
        }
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
            destFile.delete();
        }
        return fallbackUri != null ? streamUriToClipFile(fallbackUri, effectiveMime) : null;
    }

    /** Streams an image URI directly to cache/clip_images without buffering full image in RAM. */
    private StagedImage streamUriToClipFile(Uri uri, String mimeType) {
        File destFile = ClipImageServer.newClipImageFile(context, "phone_clip_", mimeType);

        if ("file".equalsIgnoreCase(uri.getScheme())) {
            try {
                File f = new File(uri.getPath());
                if (f.exists()) {
                    try (InputStream is = new FileInputStream(f)) {
                        String sha = ClipImageServer.streamBoundedToFileWithSha256(is, destFile, ClipImageServer.MAX_IMAGE_BYTES);
                        if (sha != null) return new StagedImage(destFile, destFile.length(), sha);
                    }
                }
            } catch (Throwable ignored) {}
        }

        // 1. Try standard ContentResolver first
        try (InputStream is = context.getContentResolver().openInputStream(uri)) {
            String sha = ClipImageServer.streamBoundedToFileWithSha256(is, destFile, ClipImageServer.MAX_IMAGE_BYTES);
            if (sha != null) return new StagedImage(destFile, destFile.length(), sha);
        } catch (SecurityException se) {
            Log.w(TAG, "ContentResolver cannot read URI directly, trying Shizuku shell: " + uri);
        } catch (Throwable t) {
            Log.w(TAG, "Error opening URI via ContentResolver, trying Shizuku shell", t);
        }

        // 2. Fallback: Shizuku shell content read --uri <URI>
        if (Shizuku.pingBinder()) {
            try {
                IShizukuService shizukuService = IShizukuService.Stub.asInterface(Shizuku.getBinder());
                if (shizukuService != null) {
                    IRemoteProcess proc = shizukuService.newProcess(
                            new String[]{"content", "read", "--uri", uri.toString()},
                            null, null
                    );
                    String sha = null;
                    android.os.ParcelFileDescriptor pfd = proc.getInputStream();
                    if (pfd != null) {
                        try (InputStream is = new android.os.ParcelFileDescriptor.AutoCloseInputStream(pfd)) {
                            sha = ClipImageServer.streamBoundedToFileWithSha256(is, destFile, ClipImageServer.MAX_IMAGE_BYTES);
                        }
                    }
                    proc.waitFor();
                    if (sha != null) {
                        Log.i(TAG, "Streamed " + destFile.length() + " bytes from URI via Shizuku shell!");
                        return new StagedImage(destFile, destFile.length(), sha);
                    } else {
                        String errText = "";
                        try {
                            android.os.ParcelFileDescriptor epfd = proc.getErrorStream();
                            if (epfd != null) {
                                try (InputStream eis = new android.os.ParcelFileDescriptor.AutoCloseInputStream(epfd)) {
                                    byte[] eb = new byte[1024];
                                    int er = eis.read(eb);
                                    if (er > 0) errText = new String(eb, 0, er).trim();
                                }
                            }
                        } catch (Throwable ignored) {}
                        Log.w(TAG, "Shizuku content read returned empty for " + uri + " exit=" + proc.exitValue() + " err=" + errText);
                    }
                }
            } catch (Throwable t) {
                Log.e(TAG, "Failed reading URI via Shizuku shell", t);
            }
        }
        //noinspection ResultOfMethodCallIgnored
        destFile.delete();
        return null;
    }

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

    public void setClipboardFileOrUri(java.io.File file, String mimeType) {
        if (file == null || !file.exists()) return;
        try {
            java.io.File dir = ClipImageServer.imageDir(context);
            java.io.File dest = new java.io.File(dir, file.getName());
            if (!file.getAbsolutePath().equals(dest.getAbsolutePath())) {
                java.nio.file.Files.copy(file.toPath(), dest.toPath(), java.nio.file.StandardCopyOption.REPLACE_EXISTING);
            }
            setClipboardImage(dest, mimeType, null);
        } catch (Throwable t) {
            Log.e(TAG, "Error copying file to clip_images", t);
            setClipboardUri(android.net.Uri.fromFile(file), mimeType);
        }
    }

    /**
     * Writes an image file to the phone clipboard via ClipFileProvider. Tries
     * direct ClipboardManager first, then Shizuku, and runs {@code onUnavailable}
     * when neither can apply it so the focus reader can take over.
     */
    public void setClipboardImage(java.io.File imageFile, String mimeType, Runnable onUnavailable) {
        if (imageFile == null || !imageFile.exists()) return;
        final String effectiveMime = (mimeType != null && !mimeType.isEmpty()) ? mimeType : "image/png";
        android.net.Uri contentUri = android.net.Uri.parse("content://" + ClipFileProvider.AUTHORITY + "/" + imageFile.getName());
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

    private void applyClipWithFallback(ClipData clip, String label, Runnable onBeforeShizuku,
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

    private boolean invokeShizukuSetPrimaryClip(ClipData clip) {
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
}
