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
abstract class ClipboardMonitorPrivilegedBridge extends ClipboardMonitorState {
    public void setListener(OnClipboardChangeListener listener) {
        this.listener = listener;
    }
    public void setImageListener(OnImageChangeListener listener) {
        this.imageListener = listener;
    }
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
                Log.i(TAG, "Unregistered IOnPrimaryClipChangedListener via Shizuku Shell");
                break;
            }
        } catch (Throwable t) {
            Log.w(TAG, "Failed removing Shizuku clipboard listener", t);
        }
    }
    /** Removes the Shizuku clipboard listener; async avoids binder work on BLE callbacks. */
    void unhookPrivileged() {
        final Object svc = shizukuClipboardService;
        final Object proxy = clipListenerProxy;
        resetPrivilegedHook();
        if (svc == null || proxy == null) return;
        try {
            ioExecutor.execute(() -> removeClipboardListener(svc, proxy));
        } catch (RejectedExecutionException ignored) {
        }
    }
    StagedImage streamFromFileScheme(Uri uri, File destFile) {
        if (!"file".equalsIgnoreCase(uri.getScheme())) return null;
        try {
            File f = new File(uri.getPath());
            if (!f.exists()) return null;
            try (InputStream is = new FileInputStream(f)) {
                String sha = ClipImageServer.streamBoundedToFileWithSha256(is, destFile, ClipImageServer.MAX_IMAGE_BYTES);
                if (sha != null) return new StagedImage(destFile, destFile.length(), sha);
            }
        } catch (Throwable ignored) {}
        return null;
    }
}
