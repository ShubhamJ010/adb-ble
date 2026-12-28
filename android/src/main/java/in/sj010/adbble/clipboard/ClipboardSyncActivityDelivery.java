package in.sj010.adbble.clipboard;

import in.sj010.adbble.provider.ClipFileProvider;
import in.sj010.adbble.service.AdbBleService;
import in.sj010.adbble.transfer.ClipImageServer;
import in.sj010.adbble.transfer.ShareStore;

import android.app.Activity;
import android.content.ClipData;
import android.content.ClipDescription;
import android.content.ClipboardManager;
import android.content.ContentResolver;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.pm.ProviderInfo;
import android.graphics.BitmapFactory;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Environment;
import android.os.Handler;
import android.os.Looper;
import android.os.Process;
import android.util.Log;
import android.widget.Toast;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.InputStream;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;

/**
 * The non-privileged way to read the Android clipboard: get window focus, read,
 * finish. Android 10+ only serves the clipboard to a focused app, so this
 * transparent activity is the Tier 2 reader behind the Mac pull.
 *
 * It is also the single landing spot for the manual doors — the Quick Settings
 * tile and the system share sheet — because both are the same read/send path
 * with a different way in.
 *
 * The same focus window writes the other direction: a Mac clip that Shizuku
 * could not apply lands here and is written by the focused window instead.
 */
abstract class ClipboardSyncActivityDelivery extends ClipboardSyncActivityHost {
    void toast(String message) {
        try {
            Toast.makeText(this, message, Toast.LENGTH_SHORT).show();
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
            AdbBleService.queueOfflineClip(this, clean, origin);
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
                || authority.startsWith(getPackageName())) {
            return false;
        }
        String path = uri.getPath();
        if (path != null && path.contains("..")) {
            return false;
        }
        ProviderInfo provider = getPackageManager().resolveContentProvider(authority, 0);
        return provider == null || (!getPackageName().equals(provider.packageName)
                && (provider.exported
                || checkUriPermission(uri, Process.myPid(), Process.myUid(),
                Intent.FLAG_GRANT_READ_URI_PERMISSION) == PackageManager.PERMISSION_GRANTED));
    }
    InputStream openContentStream(Uri uri) throws java.io.FileNotFoundException {
        if (!isSafeContentUri(uri)) {
            throw new java.io.FileNotFoundException("Blocked unsafe content URI");
        }
        return getContentResolver().openInputStream(uri);
    }
    void clearPendingWork() {
        wantPull = false;
        pendingPullId = 0L;
        wantTile = false;
        pendingPushText = null;
        pendingPushImageName = null;
        pendingPushImageMime = null;
    }
}
