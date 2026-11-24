package in.sj010.adbble;

import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;

import moe.shizuku.server.IRemoteProcess;
import moe.shizuku.server.IShizukuService;
import rikka.shizuku.Shizuku;

/**
 * Monitors Android primary clipboard changes.
 * Uses Shizuku to grant background READ_CLIPBOARD appop on Android 10+.
 */
public class ClipboardMonitor {
    private static final String TAG = "ClipboardMonitor";
    private static final long DEBOUNCE_MS = 300;

    public interface OnClipboardChangeListener {
        void onClipboardChanged(String topItem);
    }

    private final Context context;
    private final ClipboardHistory history;
    private final ClipboardManager clipboardManager;
    private final Handler handler = new Handler(Looper.getMainLooper());
    private OnClipboardChangeListener listener;
    private long lastClipTime = 0;
    private boolean isStarted = false;

    public ClipboardMonitor(Context context, ClipboardHistory history) {
        this.context = context;
        this.history = history;
        this.clipboardManager = (ClipboardManager) context.getSystemService(Context.CLIPBOARD_SERVICE);
    }

    public void setListener(OnClipboardChangeListener listener) {
        this.listener = listener;
    }

    private Object shizukuClipboardService;
    private java.lang.reflect.Method getPrimaryClipMethod;
    private java.lang.reflect.Method cachedSetPrimaryClipMethod;

    public synchronized void start() {
        if (isStarted) return;
        isStarted = true;

        new Thread(() -> {
            if (!Shizuku.pingBinder()) {
                Log.i(TAG, "Shizuku not running, skipping background clipboard hook");
                return;
            }
            try {
                android.os.IBinder baseBinder = rikka.shizuku.SystemServiceHelper.getSystemService("clipboard");
                if (baseBinder == null) {
                    Log.e(TAG, "Clipboard base binder null");
                    return;
                }

                Class<?> stubClass = Class.forName("android.content.IClipboard$Stub", true, Context.class.getClassLoader());
                java.lang.reflect.Method asInterface = stubClass.getMethod("asInterface", android.os.IBinder.class);
                shizukuClipboardService = asInterface.invoke(null, new rikka.shizuku.ShizukuBinderWrapper(baseBinder));
                Log.i(TAG, "Created shizukuClipboardService: " + shizukuClipboardService);

                Class<?> iface = clipboardInterface();
                if (iface == null) {
                    Log.e(TAG, "IClipboard interface not found");
                    return;
                }
                getPrimaryClipMethod = findMethod(iface, "getPrimaryClip");

                // Register listener via Shizuku shell identity
                Class<?> listenerIface = Class.forName("android.content.IOnPrimaryClipChangedListener", true, Context.class.getClassLoader());
                android.os.Binder stubBinder = new android.os.Binder() {
                    @Override
                    protected boolean onTransact(int code, android.os.Parcel data, android.os.Parcel reply, int flags) throws android.os.RemoteException {
                        if (code == 1) { // TRANSACTION_dispatchPrimaryClipChanged
                            data.enforceInterface("android.content.IOnPrimaryClipChangedListener");
                            handler.post(ClipboardMonitor.this::checkAndReadClipboardViaShizuku);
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
                                handler.post(ClipboardMonitor.this::checkAndReadClipboardViaShizuku);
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
                        m.invoke(shizukuClipboardService, invokeArgs);
                        Log.i(TAG, "Registered IOnPrimaryClipChangedListener via Shizuku Shell!");
                        break;
                    }
                }

                // Read current initial clip
                handler.post(this::checkAndReadClipboardViaShizuku);
            } catch (Throwable t) {
                Log.e(TAG, "Failed hooking clipboard with Shizuku", t);
            }
        }).start();

        Log.i(TAG, "Clipboard monitor started");
    }

    public synchronized void stop() {
        if (!isStarted) return;
        isStarted = false;
        Log.i(TAG, "Clipboard monitor stopped");
    }

    private volatile String lastPushedFromMac = null;

    /** The `IClipboard` interface exposed by the Shizuku clipboard binder, if bound. */
    private Class<?> clipboardInterface() {
        if (shizukuClipboardService == null) return null;
        for (Class<?> c : shizukuClipboardService.getClass().getInterfaces()) {
            if (c.getName().contains("IClipboard")) {
                return c;
            }
        }
        return null;
    }

    private static java.lang.reflect.Method findMethod(Class<?> iface, String name) {
        for (java.lang.reflect.Method m : iface.getDeclaredMethods()) {
            if (name.equals(m.getName())) {
                return m;
            }
        }
        return null;
    }

    private void checkAndReadClipboardViaShizuku() {
        long now = System.currentTimeMillis();
        if (now - lastClipTime < DEBOUNCE_MS) {
            return;
        }
        lastClipTime = now;

        if (shizukuClipboardService == null || getPrimaryClipMethod == null) return;
        try {
            Class<?>[] pTypes = getPrimaryClipMethod.getParameterTypes();
            Object[] args = new Object[pTypes.length];
            args[0] = "com.android.shell";
            if (pTypes.length > 1) args[1] = null; // attributionTag
            if (pTypes.length > 2) args[2] = 0;    // userId
            if (pTypes.length > 3) args[3] = 0;    // deviceId

            ClipData clip = (ClipData) getPrimaryClipMethod.invoke(shizukuClipboardService, args);
            if (clip != null && clip.getItemCount() > 0) {
                CharSequence text = clip.getItemAt(0).coerceToText(context);
                if (text != null && text.length() > 0) {
                    String str = text.toString();
                    // Only the change right after a Mac push can be that push's echo.
                    String echo = lastPushedFromMac;
                    lastPushedFromMac = null;
                    if (echo != null && str.trim().equals(echo)) {
                        Log.i(TAG, "Skipping echo of clip pushed from Mac");
                        return;
                    }
                    if (history.push(str)) {
                        Log.i(TAG, "New clip captured via Shizuku (" + str.length() + " chars): " +
                                (str.length() > 30 ? str.substring(0, 30) + "..." : str));
                        if (listener != null) {
                            listener.onClipboardChanged(history.getTop());
                        }
                    }
                }
            }
        } catch (Throwable t) {
            Log.e(TAG, "Error reading clipboard via Shizuku", t);
        }
    }

    public void setClipboardText(String text) {
        if (text == null || text.trim().isEmpty()) return;
        lastPushedFromMac = text.trim();

        new Thread(() -> {
            if (shizukuClipboardService == null) {
                Log.w(TAG, "Cannot set clipboard, Shizuku clipboard service not ready");
                return;
            }
            try {
                if (cachedSetPrimaryClipMethod == null) {
                    Class<?> iface = clipboardInterface();
                    cachedSetPrimaryClipMethod = iface != null ? findMethod(iface, "setPrimaryClip") : null;
                }

                if (cachedSetPrimaryClipMethod == null) return;

                ClipData clip = ClipData.newPlainText("mac_ble_sync", text);
                Class<?>[] pTypes = cachedSetPrimaryClipMethod.getParameterTypes();
                Object[] invokeArgs = new Object[pTypes.length];
                invokeArgs[0] = clip;
                if (pTypes.length > 1) invokeArgs[1] = "com.android.shell";
                if (pTypes.length > 2) invokeArgs[2] = null; // attributionTag
                if (pTypes.length > 3) invokeArgs[3] = 0;    // userId
                if (pTypes.length > 4) invokeArgs[4] = 0;    // deviceId
                cachedSetPrimaryClipMethod.invoke(shizukuClipboardService, invokeArgs);
                Log.i(TAG, "Phone clipboard successfully set via Shizuku shell! (" + text.length() + " chars)");
            } catch (Throwable t) {
                Log.e(TAG, "Failed setting clipboard via Shizuku", t);
            }
        }).start();
    }

    public void ensureAppOpsPermissionAsync() {
        new Thread(() -> {
            if (!Shizuku.pingBinder()) {
                Log.w(TAG, "Shizuku not ready, cannot grant READ_CLIPBOARD appop yet");
                return;
            }
            try {
                IShizukuService service = IShizukuService.Stub.asInterface(Shizuku.getBinder());
                if (service == null) return;

                IRemoteProcess proc = service.newProcess(
                        new String[]{"sh", "-c", "cmd appops set " + context.getPackageName() + " READ_CLIPBOARD allow"},
                        null, null
                );
                proc.waitFor();
                Log.i(TAG, "Granted READ_CLIPBOARD appop to " + context.getPackageName());
            } catch (Throwable t) {
                Log.w(TAG, "Failed to run appops command via Shizuku", t);
            }
        }).start();
    }
}
