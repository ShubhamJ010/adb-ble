package in.sj010.adbble.clipboard;

import in.sj010.adbble.FileOps;

import in.sj010.adbble.R;
import in.sj010.adbble.transfer.ClipImageServer;

import android.database.Cursor;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.provider.MediaStore;
import android.util.Log;

import java.io.File;
import java.io.InputStream;
import java.util.Locale;

import moe.shizuku.server.IRemoteProcess;
import moe.shizuku.server.IShizukuService;
import rikka.shizuku.Shizuku;

final class ClipboardMonitorContentReader {
    private final ClipboardMonitorState state;
    private final ClipboardMonitorPrivilegedBridge bridge;

    ClipboardMonitorContentReader(ClipboardMonitorState state,
                                  ClipboardMonitorPrivilegedBridge bridge) {
        this.state = state;
        this.bridge = bridge;
    }

    ClipboardMonitor.StagedImage streamFromContentResolver(Uri uri, File destFile) {
        try (InputStream is = state.context.getContentResolver().openInputStream(uri)) {
            String sha = ClipImageServer.streamBoundedToFileWithSha256(is, destFile, ClipImageServer.MAX_IMAGE_BYTES);
            if (sha != null) return new ClipboardMonitor.StagedImage(destFile, destFile.length(), sha);
        } catch (SecurityException se) {
            Log.w(ClipboardMonitorState.TAG, "ContentResolver cannot read URI directly, trying Shizuku shell: " + uri);
        } catch (Throwable t) {
            Log.w(ClipboardMonitorState.TAG, "Error opening URI via ContentResolver, trying Shizuku shell", t);
        }
        return null;
    }
    static void logShizukuReadError(IRemoteProcess proc, Uri uri) throws Exception {
        String errText = "";
        try {
            android.os.ParcelFileDescriptor epfd = proc.getErrorStream();
            if (epfd != null) {
                try (InputStream eis = new android.os.ParcelFileDescriptor.AutoCloseInputStream(epfd)) {
                    byte[] eb = new byte[1024];
                    int er = eis.read(eb);
                    if (er > 0) errText = new String(eb, 0, er, java.nio.charset.StandardCharsets.UTF_8).trim();
                }
            }
        } catch (Throwable ignored) {}
        Log.w(ClipboardMonitorState.TAG, "Shizuku content read returned empty for " + uri + " exit=" + proc.exitValue() + " err=" + errText);
    }
    static String streamProcessOutput(IRemoteProcess proc, File destFile) throws Exception {
        String sha = null;
        android.os.ParcelFileDescriptor pfd = proc.getInputStream();
        if (pfd != null) {
            try (InputStream is = new android.os.ParcelFileDescriptor.AutoCloseInputStream(pfd)) {
                sha = ClipImageServer.streamBoundedToFileWithSha256(is, destFile, ClipImageServer.MAX_IMAGE_BYTES);
            }
        }
        return sha;
    }
    ClipboardMonitor.StagedImage streamViaShizuku(Uri uri, File destFile) {
        if (!Shizuku.pingBinder()) return null;
        try {
            IShizukuService shizukuService = IShizukuService.Stub.asInterface(Shizuku.getBinder());
            if (shizukuService == null) return null;
            IRemoteProcess proc = shizukuService.newProcess(
                    new String[]{"content", "read", "--uri", uri.toString()},
                    null, null
            );
            String sha = streamProcessOutput(proc, destFile);
            proc.waitFor();
            if (sha != null) {
                Log.i(ClipboardMonitorState.TAG, "Streamed " + destFile.length() + " bytes from URI via Shizuku shell!");
                return new ClipboardMonitor.StagedImage(destFile, destFile.length(), sha);
            }
            logShizukuReadError(proc, uri);
        } catch (Throwable t) {
            Log.e(ClipboardMonitorState.TAG, "Failed reading URI via Shizuku shell", t);
        }
        return null;
    }
    /** Streams an image URI directly to cache/clip_images without buffering full image in RAM. */
    ClipboardMonitor.StagedImage streamUriToClipFile(Uri uri, String mimeType) {
        File destFile = ClipImageServer.newClipImageFile(state.context, "phone_clip_", mimeType);
        ClipboardMonitor.StagedImage staged = bridge.streamFromFileScheme(uri, destFile);
        if (staged != null) return staged;
        // 1. Try standard ContentResolver first
        staged = streamFromContentResolver(uri, destFile);
        if (staged != null) return staged;
        // 2. Fallback: Shizuku shell content read --uri <URI>
        staged = streamViaShizuku(uri, destFile);
        if (staged != null) return staged;
        //noinspection ResultOfMethodCallIgnored
        FileOps.delete(destFile);
        return null;
    }
    Cursor queryRecentScreenshotsCursor(String[] projection, long sinceSec) {
        String selection = MediaStore.Images.Media.DATE_ADDED + " >= ?";
        String[] args = new String[]{String.valueOf(sinceSec)};
        String baseSort = MediaStore.Images.Media.DATE_ADDED + " DESC, " + MediaStore.Images.Media._ID + " DESC";
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            Bundle queryArgs = new Bundle();
            queryArgs.putString(android.content.ContentResolver.QUERY_ARG_SQL_SELECTION, selection);
            queryArgs.putStringArray(android.content.ContentResolver.QUERY_ARG_SQL_SELECTION_ARGS, args);
            queryArgs.putString(android.content.ContentResolver.QUERY_ARG_SQL_SORT_ORDER, baseSort);
            queryArgs.putInt(android.content.ContentResolver.QUERY_ARG_SQL_LIMIT, 5);
            return state.context.getContentResolver().query(
                    MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                    projection,
                    queryArgs,
                    null
            );
        }
        return state.context.getContentResolver().query(
                MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                projection,
                selection,
                args,
                baseSort + " LIMIT 5"
        );
    }
    static String[] oemScreenshotFolders() {
        String mfr = Build.MANUFACTURER != null ? Build.MANUFACTURER.toLowerCase(Locale.US) : "";
        if (mfr.contains("samsung") || mfr.contains("xiaomi") || mfr.contains("redmi") || mfr.contains("poco")) {
            return new String[]{"dcim/screenshots", "pictures/screenshots"};
        }
        if (mfr.contains("vivo") || mfr.contains("iqoo")) {
            return new String[]{"dcim/screenshots", "pictures/screenshots", "screenshots/"};
        }
        return new String[]{"pictures/screenshots", "dcim/screenshots"};
    }
    static int cursorInt(Cursor cursor, int col, int fallback) {
        return col >= 0 ? cursor.getInt(col) : fallback;
    }
}
