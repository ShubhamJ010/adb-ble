package in.sj010.adbble.adb;

import android.os.ParcelFileDescriptor;
import android.util.Log;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.TimeUnit;

import moe.shizuku.server.IRemoteProcess;
import moe.shizuku.server.IShizukuService;
import rikka.shizuku.Shizuku;

/** Bounded Shizuku shell runner: the one place that spawns `sh -c`. Call off-main; blocks up to the timeout. */
public final class ShizukuShell {
    private static final String TAG = "ShizukuShell";
    private static final long DEFAULT_TIMEOUT_SEC = 5L;

    private ShizukuShell() {}

    public static Integer exec(String cmd) {
        return exec(cmd, DEFAULT_TIMEOUT_SEC, false, null);
    }

    public static Integer exec(String cmd, long timeoutSec) {
        return exec(cmd, timeoutSec, false, null);
    }

    /** Exit code, or null on dead binder/timeout/error. Output appended to `outBuf` when capturing. */
    public static Integer exec(String cmd, long timeoutSec, boolean captureOutput, StringBuilder outBuf) {
        IRemoteProcess process = null;
        try {
            IShizukuService service = IShizukuService.Stub.asInterface(Shizuku.getBinder());
            if (service == null) {
                Log.w(TAG, "IShizukuService binder is null");
                return null;
            }
            process = service.newProcess(new String[]{"sh", "-c", cmd}, null, null);
            closeQuietly(process.getOutputStream());
            closeQuietly(process.getErrorStream());

            if (captureOutput && outBuf != null) {
                try (InputStream in = new ParcelFileDescriptor.AutoCloseInputStream(process.getInputStream())) {
                    outBuf.append(readAllUtf8(in));
                }
            } else {
                closeQuietly(process.getInputStream());
            }

            if (!process.waitForTimeout(timeoutSec, TimeUnit.SECONDS.name())) {
                Log.w(TAG, "Shizuku command timed out: " + cmd);
                return null;
            }
            return process.exitValue();
        } catch (Throwable t) {
            Log.e(TAG, "Error running Shizuku command", t);
            return null;
        } finally {
            if (process != null) {
                try {
                    process.destroy();
                } catch (Throwable ignored) {
                }
            }
        }
    }

    private static String readAllUtf8(InputStream in) throws IOException {
        ByteArrayOutputStream baos = new ByteArrayOutputStream();
        byte[] buf = new byte[4096];
        int n;
        while ((n = in.read(buf)) != -1) {
            baos.write(buf, 0, n);
        }
        return new String(baos.toByteArray(), StandardCharsets.UTF_8);
    }

    private static void closeQuietly(ParcelFileDescriptor pfd) {
        if (pfd != null) {
            try {
                pfd.close();
            } catch (IOException ignored) {
            }
        }
    }
}
