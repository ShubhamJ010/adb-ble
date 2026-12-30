package in.sj010.adbble.clipboard;

import android.content.Context;
import android.content.pm.PackageManager;
import android.database.ContentObserver;
import android.net.Uri;
import android.os.Build;
import android.provider.MediaStore;
import android.util.Log;

import java.util.Locale;

import rikka.shizuku.Shizuku;

final class ClipboardMonitorHelpers {
    private final ClipboardMonitorState state;
    private final ClipboardMonitorScreenshotScanner scanner;

    ClipboardMonitorHelpers(ClipboardMonitorState state,
                            ClipboardMonitorScreenshotScanner scanner) {
        this.state = state;
        this.scanner = scanner;
    }

    static boolean isDeadBinder(Throwable t) {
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
    static boolean isConcreteImageMime(String mime) {
        return mime != null && mime.startsWith("image/") && !"image/*".equals(mime);
    }
    static String resolveImageMimeIfImage(Context context, Uri uri, String hintMime) {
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
    /** Resolves a concrete image MIME type from clip metadata or URI, or null if not an image. */
    static String resolveImageMime(Context context, android.content.ClipDescription desc, Uri uri) {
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
    boolean isAutoSyncScreenshotsEnabled() {
        return state.autoSyncScreenshotsEnabled;
    }
    static java.lang.reflect.Method findMethod(Class<?> iface, String name) {
        for (java.lang.reflect.Method m : iface.getDeclaredMethods()) {
            if (name.equals(m.getName())) {
                return m;
            }
        }
        return null;
    }
    static boolean isShizukuPermitted() {
        try {
            return Shizuku.pingBinder()
                    && Shizuku.checkSelfPermission() == PackageManager.PERMISSION_GRANTED;
        } catch (Throwable t) {
            return false;
        }
    }
    void registerScreenshotObserver() {
        state.handler.post(() -> {
            if (state.screenshotObserver != null) return;
            state.monitorStartTimeSec = System.currentTimeMillis() / 1000L;
            state.screenshotObserver = new ContentObserver(state.handler) {
                @Override
                public void onChange(boolean selfChange) {
                    onChange(selfChange, null);
                }

                @Override
                public void onChange(boolean selfChange, Uri uri) {
                    state.handler.removeCallbacks(scanner.screenshotCheckRunnable);
                    state.handler.postDelayed(scanner.screenshotCheckRunnable, ClipboardMonitorState.DEBOUNCE_MS);
                }
            };
            try {
                state.context.getContentResolver().registerContentObserver(
                        MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                        true,
                        state.screenshotObserver
                );
                Log.i(ClipboardMonitorState.TAG, "Registered MediaStore screenshot observer (OEM=" + Build.MANUFACTURER + ")");
            } catch (Throwable t) {
                Log.e(ClipboardMonitorState.TAG, "Failed registering screenshot observer", t);
                state.screenshotObserver = null;
            }
        });
    }
    void unregisterScreenshotObserver() {
        state.handler.post(() -> {
            state.handler.removeCallbacks(scanner.screenshotCheckRunnable);
            if (state.screenshotObserver != null) {
                try {
                    state.context.getContentResolver().unregisterContentObserver(state.screenshotObserver);
                } catch (Throwable ignored) {}
                state.screenshotObserver = null;
                Log.i(ClipboardMonitorState.TAG, "Unregistered MediaStore screenshot observer");
            }
        });
    }
}
