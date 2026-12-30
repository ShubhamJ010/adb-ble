package in.sj010.adbble.clipboard;

import in.sj010.adbble.transfer.ClipImageServer;

import android.net.Uri;
import android.util.Log;

import java.io.File;
import java.io.FileInputStream;
import java.io.InputStream;
import java.util.concurrent.RejectedExecutionException;

import rikka.shizuku.Shizuku;

final class ClipboardMonitorPrivilegedBridge {
    private final ClipboardMonitorState state;

    ClipboardMonitorPrivilegedBridge(ClipboardMonitorState state) {
        this.state = state;
    }

    /** True when the privileged (Shizuku) clipboard path can serve a pull. */
    boolean isPrivilegedReadReady() {
        return state.shizukuClipboardService != null && state.getPrimaryClipMethod != null;
    }
    /** Clears cached Shizuku binder references so dead binders can re-hook. */
    void resetPrivilegedHook() {
        state.hookGeneration.incrementAndGet();
        state.shizukuClipboardService = null;
        state.clipListenerProxy = null;
        state.getPrimaryClipMethod = null;
        state.cachedSetPrimaryClipMethod = null;
    }
    /** The `IClipboard` interface exposed by a Shizuku clipboard binder, if valid. */
    static Class<?> clipboardInterface(Object svc) {
        if (svc == null) return null;
        for (Class<?> c : svc.getClass().getInterfaces()) {
            if (c.getName().contains("IClipboard")) {
                return c;
            }
        }
        return null;
    }
    static void removeClipboardListener(Object svc, Object proxy) {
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
                Log.i(ClipboardMonitorState.TAG, "Unregistered IOnPrimaryClipChangedListener via Shizuku Shell");
                break;
            }
        } catch (Throwable t) {
            Log.w(ClipboardMonitorState.TAG, "Failed removing Shizuku clipboard listener", t);
        }
    }
    /** Removes the Shizuku clipboard listener; async avoids binder work on BLE callbacks. */
    void unhookPrivileged() {
        final Object svc = state.shizukuClipboardService;
        final Object proxy = state.clipListenerProxy;
        resetPrivilegedHook();
        if (svc == null || proxy == null) return;
        try {
            state.ioExecutor.execute(() -> removeClipboardListener(svc, proxy));
        } catch (RejectedExecutionException ignored) {
        }
    }
    ClipboardMonitor.StagedImage streamFromFileScheme(Uri uri, File destFile) {
        if (!"file".equalsIgnoreCase(uri.getScheme())) return null;
        try {
            File f = new File(uri.getPath());
            if (!f.exists()) return null;
            try (InputStream is = new FileInputStream(f)) {
                String sha = ClipImageServer.streamBoundedToFileWithSha256(is, destFile, ClipImageServer.MAX_IMAGE_BYTES);
                if (sha != null) return new ClipboardMonitor.StagedImage(destFile, destFile.length(), sha);
            }
        } catch (Throwable ignored) {}
        return null;
    }
}
