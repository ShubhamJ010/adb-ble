package in.sj010.adbble.clipboard;

import android.content.Context;
import android.util.Log;

import java.util.concurrent.RejectedExecutionException;

import rikka.shizuku.Shizuku;

final class ClipboardMonitorHookScheduler {
    private final ClipboardMonitorState state;
    private final ClipboardMonitorPrivilegedBridge bridge;
    private final ClipboardMonitorClipReader clipReader;

    ClipboardMonitorHookScheduler(ClipboardMonitorState state,
                                  ClipboardMonitorPrivilegedBridge bridge,
                                  ClipboardMonitorClipReader clipReader) {
        this.state = state;
        this.bridge = bridge;
        this.clipReader = clipReader;
    }

    void scheduleClipboardCheck() {
        if (!state.isStarted || !state.macConnected || state.ioExecutor.isShutdown()) return;
        try {
            state.ioExecutor.execute(() -> clipReader.checkAndReadClipboardViaShizuku(false));
        } catch (RejectedExecutionException ignored) {
        }
    }
    /**
     * (Re)binds the Shizuku clipboard service. Safe to call again: Shizuku may
     * appear, or be granted, after the service started.
     */
    void hookPrivileged() {
        if (!state.isStarted || bridge.isPrivilegedReadReady() || state.ioExecutor.isShutdown()) return;
        if (!state.hooking.compareAndSet(false, true)) {
            state.rehookRequested.set(true);
            return;
        }
        final int gen = state.hookGeneration.get();
        try {
            state.ioExecutor.execute(() -> runHook(gen));
        } catch (RejectedExecutionException ignored) {
            state.hooking.set(false);
        }
    }
    private void runHook(int gen) {
        try {
            if (!state.isStarted || state.hookGeneration.get() != gen || !state.macConnected) return;
            if (!ClipboardMonitorHelpers.isShizukuPermitted()) {
                Log.i(ClipboardMonitorState.TAG, "Shizuku not ready/permitted, skipping background clipboard hook");
                return;
            }
            android.os.IBinder baseBinder = rikka.shizuku.SystemServiceHelper.getSystemService("clipboard");
            if (baseBinder == null) {
                Log.e(ClipboardMonitorState.TAG, "Clipboard base binder null");
                return;
            }
            Object svc = createClipboardService(baseBinder);
            Class<?> iface = ClipboardMonitorPrivilegedBridge.clipboardInterface(svc);
            if (iface == null) {
                Log.e(ClipboardMonitorState.TAG, "IClipboard interface not found");
                return;
            }
            java.lang.reflect.Method readMethod = ClipboardMonitorHelpers.findMethod(iface, "getPrimaryClip");
            Object listenerProxy = createClipboardListener();
            registerClipboardListener(svc, iface, listenerProxy);
            if (commitHook(gen, svc, readMethod, listenerProxy)) {
                // Read current initial clip off the main looper
                scheduleClipboardCheck();
            }
        } catch (Throwable t) {
            bridge.resetPrivilegedHook();
            Log.e(ClipboardMonitorState.TAG, "Failed hooking clipboard with Shizuku", t);
        } finally {
            finishHookAttempt();
        }
    }
    private void finishHookAttempt() {
        state.hooking.set(false);
        if (state.rehookRequested.getAndSet(false)
                && state.isStarted && state.macConnected && !bridge.isPrivilegedReadReady()) {
            hookPrivileged();
        }
    }
    private static Object createClipboardService(android.os.IBinder baseBinder) throws Exception {
        Class<?> stubClass = Class.forName("android.content.IClipboard$Stub", true, Context.class.getClassLoader());
        java.lang.reflect.Method asInterface = stubClass.getMethod("asInterface", android.os.IBinder.class);
        Object svc = asInterface.invoke(null, new rikka.shizuku.ShizukuBinderWrapper(baseBinder));
        Log.i(ClipboardMonitorState.TAG, "Created shizukuClipboardService: " + svc);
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
                state.clipListenerProxy = listenerProxy;
                Log.i(ClipboardMonitorState.TAG, "Registered IOnPrimaryClipChangedListener via Shizuku Shell!");
                break;
            }
        }
    }
    private boolean commitHook(int gen, Object svc, java.lang.reflect.Method readMethod,
                               Object listenerProxy) {
        synchronized (state) {
            if (!state.isStarted || state.hookGeneration.get() != gen || !state.macConnected || !Shizuku.pingBinder()) {
                ClipboardMonitorPrivilegedBridge.removeClipboardListener(svc, listenerProxy);
                if (listenerProxy.equals(state.clipListenerProxy)) state.clipListenerProxy = null;
                Log.i(ClipboardMonitorState.TAG, "Discarding stale Shizuku clipboard hook (died, stopped, or disconnected mid-hook)");
                return false;
            }
            state.getPrimaryClipMethod = readMethod;
            state.shizukuClipboardService = svc;
            return true;
        }
    }
    void setLastPushedFromMacSha256(String sha256) {
        ClipboardEchoGuard.get().markSha256(sha256);
    }
}
