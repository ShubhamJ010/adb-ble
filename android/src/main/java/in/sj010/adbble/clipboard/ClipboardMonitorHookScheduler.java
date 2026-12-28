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
abstract class ClipboardMonitorHookScheduler extends ClipboardMonitorClipReader {
    void scheduleClipboardCheck() {
        if (!isStarted || !macConnected || ioExecutor.isShutdown()) return;
        try {
            ioExecutor.execute(() -> checkAndReadClipboardViaShizuku(false));
        } catch (RejectedExecutionException ignored) {
        }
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
            ioExecutor.execute(() -> runHook(gen));
        } catch (RejectedExecutionException ignored) {
            hooking.set(false);
        }
    }
    private void runHook(int gen) {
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
            Object svc = createClipboardService(baseBinder);
            Class<?> iface = clipboardInterface(svc);
            if (iface == null) {
                Log.e(TAG, "IClipboard interface not found");
                return;
            }
            java.lang.reflect.Method readMethod = findMethod(iface, "getPrimaryClip");
            Object listenerProxy = createClipboardListener();
            registerClipboardListener(svc, iface, listenerProxy);
            if (commitHook(gen, svc, readMethod, listenerProxy)) {
                // Read current initial clip off the main looper
                scheduleClipboardCheck();
            }
        } catch (Throwable t) {
            resetPrivilegedHook();
            Log.e(TAG, "Failed hooking clipboard with Shizuku", t);
        } finally {
            finishHookAttempt();
        }
    }
    private void finishHookAttempt() {
        hooking.set(false);
        if (rehookRequested.getAndSet(false)
                && isStarted && macConnected && !isPrivilegedReadReady()) {
            hookPrivileged();
        }
    }
    private static Object createClipboardService(android.os.IBinder baseBinder) throws Exception {
        Class<?> stubClass = Class.forName("android.content.IClipboard$Stub", true, Context.class.getClassLoader());
        java.lang.reflect.Method asInterface = stubClass.getMethod("asInterface", android.os.IBinder.class);
        Object svc = asInterface.invoke(null, new rikka.shizuku.ShizukuBinderWrapper(baseBinder));
        Log.i(TAG, "Created shizukuClipboardService: " + svc);
        return svc;
    }
    // Register listener via Shizuku shell identity
    private Object createClipboardListener() throws Exception {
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
        return java.lang.reflect.Proxy.newProxyInstance(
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
    }
    private void registerClipboardListener(Object svc, Class<?> iface, Object listenerProxy)
            throws Exception {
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
    }
    private boolean commitHook(int gen, Object svc, java.lang.reflect.Method readMethod,
                               Object listenerProxy) {
        synchronized (ClipboardMonitorHookScheduler.this) {
            if (!isStarted || hookGeneration.get() != gen || !macConnected || !Shizuku.pingBinder()) {
                removeClipboardListener(svc, listenerProxy);
                if (listenerProxy.equals(clipListenerProxy)) clipListenerProxy = null;
                Log.i(TAG, "Discarding stale Shizuku clipboard hook (died, stopped, or disconnected mid-hook)");
                return false;
            }
            getPrimaryClipMethod = readMethod;
            shizukuClipboardService = svc;
            return true;
        }
    }
    public void setLastPushedFromMacSha256(String sha256) {
        ClipboardEchoGuard.get().markSha256(sha256);
    }
}
