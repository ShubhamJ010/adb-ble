package in.sj010.adbble.transfer;

import in.sj010.adbble.FileOps;
import in.sj010.adbble.adb.ShizukuShell;
import in.sj010.adbble.clipboard.ClipboardController;
import in.sj010.adbble.service.AdbBleService;

import android.os.Environment;
import android.util.Log;

import java.util.concurrent.ExecutorService;

import rikka.shizuku.Shizuku;

/** CB04 0x0B: install an APK the transfer layer just PUT, via Shizuku pm install. */
public final class ApkInstallHandler {
    private final ExecutorService ioExecutor;
    private final ClipboardController clipboard;

    public ApkInstallHandler(ExecutorService ioExecutor, ClipboardController clipboard) {
        this.ioExecutor = ioExecutor;
        this.clipboard = clipboard;
    }

    /**
     * CB04 0x0B: install an APK the transfer layer just PUT under /Download,
     * with Shizuku `pm install` — no adb transport involved, so this also
     * works while the phone dozes (the FsServer wake already proved the
     * radio path). Runs on ioExecutor, never the BLE thread; a Mac-staged
     * temp copy is deleted either way, a shared APK stays put, and the
     * Mac gets one reply frame.
     */
    private static final class InstallOutcome {
        boolean ok;
        String error;
    }

    public void installApkFromTransfer(byte[] payload) {
        ioExecutor.execute(() -> runTransferInstall(payload));
    }

    private void runTransferInstall(byte[] payload) {
        boolean ok = false;
        String error = null;
        java.io.File apkFile = null;
        try {
            apkFile = resolveTransferApk(payload);
            InstallOutcome outcome = runPmInstall(apkFile);
            ok = outcome.ok;
            error = outcome.error;
        } catch (Throwable t) {
            Log.w(AdbBleService.TAG, "transfer install failed", t);
            error = t.getMessage() != null ? t.getMessage() : "install failed";
        } finally {
            // Only Mac-staged temp copies are consumed; an APK the
            // user shared into Download stays where they put it.
            if (apkFile != null && apkFile.getName().startsWith("adbble-install-")) {
                FileOps.delete(apkFile);
            }
        }
        Log.i(AdbBleService.TAG, "transfer install · ok=" + ok + (error != null ? " · " + error : ""));
        if (clipboard.ble() != null) clipboard.ble().notifyInstallResult(ok, error);
    }

    private java.io.File resolveTransferApk(byte[] payload) throws Exception {
        String rel = new String(payload, 1, payload.length - 1,
                java.nio.charset.StandardCharsets.UTF_8);
        if (!rel.startsWith("Download/") || !rel.endsWith(".apk")
                || rel.contains("..") || !rel.matches("[A-Za-z0-9._/-]+")) {
            throw new IllegalArgumentException("bad install path");
        }
        java.io.File apkFile = new java.io.File(Environment.getExternalStorageDirectory(), rel);
        String root = Environment.getExternalStorageDirectory().getCanonicalPath();
        if (!apkFile.getCanonicalPath().startsWith(root + java.io.File.separator)
                || !apkFile.isFile()) {
            throw new IllegalArgumentException("install file not found");
        }
        return apkFile;
    }

    private InstallOutcome runPmInstall(java.io.File apkFile) throws Exception {
        InstallOutcome outcome = new InstallOutcome();
        if (!Shizuku.pingBinder()) {
            outcome.error = "Shizuku not running";
            return outcome;
        }
        // system_server cannot read /sdcard (FUSE) files, so
        // stage the APK under /data/local/tmp where pm can.
        // Output goes to a file, not the process pipes:
        // Shizuku pipe reads proved lossy (SIGPIPE deaths).
        String stagingDir = "/data" + java.io.File.separator
                + "local" + java.io.File.separator + "tmp";
        String tmp = stagingDir + "/adbble-install.apk";
        String outFile = stagingDir + "/adbble-pm.out";
        String cmd = "cp '" + apkFile.getAbsolutePath() + "' " + tmp
                + " && pm install -r -g " + tmp
                + " > " + outFile + " 2>&1"
                + "; ec=$?; rm -f " + tmp + "; exit $ec";
        Integer code = ShizukuShell.exec(cmd, 120);
        String combined = readProcessFile(outFile).trim();
        outcome.ok = combined.contains("Success");
        if (!outcome.ok) outcome.error = installError(combined, code);
        return outcome;
    }

    private static String installError(String combined, Integer code) {
        String last = "";
        for (String line : combined.split("\n")) {
            String trimmed = line.trim();
            if (!trimmed.isEmpty()) last = trimmed;
        }
        return last.isEmpty() ? "pm install failed (" + code + ")" : last;
    }

    static String readProcessFile(String path) {
        try {
            byte[] bytes = java.nio.file.Files.readAllBytes(java.nio.file.Paths.get(path));
            return new String(bytes, java.nio.charset.StandardCharsets.UTF_8);
        } catch (Throwable ignored) {
            return "";
        } finally {
            try {
                java.nio.file.Files.deleteIfExists(java.nio.file.Paths.get(path));
            } catch (Throwable ignored) {
            }
        }
    }
}
