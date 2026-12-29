package in.sj010.adbble.clipboard;

import in.sj010.adbble.FileOps;

import android.content.ContentUris;
import android.database.Cursor;
import android.net.Uri;
import android.os.Build;
import android.provider.MediaStore;
import android.util.Log;

import java.util.ArrayList;
import java.util.List;

abstract class ClipboardMonitorScreenshotScanner extends ClipboardMonitorScreenshotCursor {
    static ScreenshotColumns screenshotColumns(Cursor cursor) {
        ScreenshotColumns cols = new ScreenshotColumns();
        cols.id = cursor.getColumnIndex(MediaStore.Images.Media._ID);
        cols.name = cursor.getColumnIndex(MediaStore.Images.Media.DISPLAY_NAME);
        cols.mime = cursor.getColumnIndex(MediaStore.Images.Media.MIME_TYPE);
        cols.data = cursor.getColumnIndex(MediaStore.Images.Media.DATA);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            cols.pending = cursor.getColumnIndex(MediaStore.Images.Media.IS_PENDING);
            cols.rel = cursor.getColumnIndex(MediaStore.Images.Media.RELATIVE_PATH);
            cols.bucket = cursor.getColumnIndex(MediaStore.Images.Media.BUCKET_DISPLAY_NAME);
        } else {
            cols.pending = -1;
            cols.rel = -1;
            cols.bucket = -1;
        }
        return cols;
    }
    List<ScreenshotCandidate> readRecentScreenshotCandidates(long sinceSec) {
        List<ScreenshotCandidate> candidates = new ArrayList<>();
        try (Cursor cursor = queryRecentScreenshotsCursor(screenshotProjection(), sinceSec)) {
            if (cursor == null) return candidates;
            ScreenshotColumns cols = screenshotColumns(cursor);
            int checked = 0;
            while (cursor.moveToNext() && checked < 5) {
                checked++;
                ScreenshotCandidate cand = readScreenshotRow(cursor, cols);
                if (cand != null) candidates.add(cand);
            }
        } catch (Throwable t) {
            Log.w(TAG, "Failed querying MediaStore screenshots", t);
        }
        return candidates;
    }
    void deliverScreenshot(ScreenshotCandidate cand) {
        Uri uri = ContentUris.withAppendedId(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, cand.id);
        StagedImage staged = streamUriToClipFile(uri, cand.mimeType);
        if (staged == null) return;
        recordSeenScreenshotId(cand.id);
        if (ClipboardEchoGuard.get().isRecentSha(staged.sha256) || staged.sha256.equalsIgnoreCase(lastScreenshotSha256)) {
            //noinspection ResultOfMethodCallIgnored
            FileOps.delete(staged.file);
            return;
        }
        lastScreenshotSha256 = staged.sha256;
        Log.i(TAG, "New OEM screenshot captured (" + cand.displayName + ", " + staged.sizeBytes
                + " bytes, sha=" + staged.sha256.substring(0, Math.min(8, staged.sha256.length())) + ")");
        if (imageListener != null) {
            imageListener.onImageChanged(staged.file, staged.sizeBytes, cand.mimeType,
                    staged.sha256, ClipItem.ORIGIN_SCREENSHOT, cand.displayName);
        }
    }
    void checkRecentScreenshots() {
        if (!macConnected || !autoSyncScreenshotsEnabled) return;
        long sinceSec = Math.max(0L, monitorStartTimeSec - 2L);
        List<ScreenshotCandidate> candidates = readRecentScreenshotCandidates(sinceSec);
        // Process oldest unseen -> newest unseen so rapid bursts arrive in order (Y -> Z).
        for (int i = candidates.size() - 1; i >= 0; i--) {
            deliverScreenshot(candidates.get(i));
        }
    }
    final Runnable screenshotCheckRunnable = () -> ioExecutor.execute(this::checkRecentScreenshots);
}
