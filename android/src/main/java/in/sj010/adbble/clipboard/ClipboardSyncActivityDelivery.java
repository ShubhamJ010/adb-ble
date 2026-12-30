package in.sj010.adbble.clipboard;

import in.sj010.adbble.provider.ClipFileProvider;
import in.sj010.adbble.service.AdbBleService;

import android.content.ContentResolver;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.pm.ProviderInfo;
import android.net.Uri;
import android.os.Environment;
import android.os.Process;
import android.widget.Toast;

import java.io.File;
import java.io.InputStream;
import java.nio.file.InvalidPathException;
import java.nio.file.Path;
import java.nio.file.Paths;

final class ClipboardSyncActivityDelivery {
    private final ClipboardSyncActivityHost host;

    ClipboardSyncActivityDelivery(ClipboardSyncActivityHost host) {
        this.host = host;
    }

    void toast(String message) {
        try {
            Toast.makeText(host.activity, message, Toast.LENGTH_SHORT).show();
        } catch (Throwable ignored) {
        }
    }
    void deliverManual(String text, String emptyToast, boolean isShare) {
        String clean = text != null ? text.trim() : "";
        if (clean.isEmpty()) {
            toast(emptyToast);
            return;
        }
        int origin = isShare ? ClipItem.ORIGIN_SHARE : ClipItem.ORIGIN_TILE;
        AdbBleService service = AdbBleService.getInstance();
        if (service == null || !service.isMacConnected()) {
            AdbBleService.queueOfflineClip(host.activity, clean, origin);
            toast("Saved for Mac");
            return;
        }
        if (!service.pushClipToMac(clean, origin)) {
            toast("Enable clipboard sync on Mac");
            return;
        }
        if (isShare) {
            toast("Sent to Mac");
        }
    }
    boolean isSafeContentUri(Uri uri) {
        if (uri == null) return false;
        if ("file".equals(uri.getScheme())) {
            // Only test/legacy senders hand out file URIs; never read app data.
            String path = uri.getPath();
            if (path == null || path.contains("..")) return false;
            try {
                String root = Environment.getExternalStorageDirectory().getCanonicalPath();
                String canonical = new File(path).getCanonicalPath();
                return canonical.startsWith(root + File.separator);
            } catch (Throwable ignored) {
                return false;
            }
        }
        if (!ContentResolver.SCHEME_CONTENT.equals(uri.getScheme())) {
            return false;
        }
        String authority = uri.getAuthority();
        if (authority == null || authority.isEmpty()
                || ClipFileProvider.AUTHORITY.equals(authority)
                || authority.startsWith(host.activity.getPackageName())) {
            return false;
        }
        String path = uri.getPath();
        if (path != null && path.contains("..")) {
            return false;
        }
        ProviderInfo provider = host.activity.getPackageManager().resolveContentProvider(authority, 0);
        return provider == null || (!host.activity.getPackageName().equals(provider.packageName)
                && (provider.exported
                || host.activity.checkUriPermission(uri, Process.myPid(), Process.myUid(),
                Intent.FLAG_GRANT_READ_URI_PERMISSION) == PackageManager.PERMISSION_GRANTED));
    }
    InputStream openContentStream(Uri uri) throws java.io.FileNotFoundException {
        if (!isSafeContentUri(uri)) {
            throw new java.io.FileNotFoundException("Blocked unsafe content URI");
        }
        String rawPath = uri.getPath();
        if (rawPath == null || rawPath.contains("..")) {
            throw new java.io.FileNotFoundException("Blocked unsafe content path");
        }
        try {
            Path normalized = Paths.get(rawPath).normalize();
            if (normalized.startsWith("/data")) {
                throw new java.io.FileNotFoundException("Blocked private content path");
            }
        } catch (InvalidPathException e) {
            throw new java.io.FileNotFoundException("Blocked invalid content path");
        }
        return host.activity.getContentResolver().openInputStream(uri);
    }
    void clearPendingWork() {
        host.wantPull = false;
        host.pendingPullId = 0L;
        host.wantTile = false;
        host.pendingPushText = null;
        host.pendingPushImageName = null;
        host.pendingPushImageMime = null;
    }
}
