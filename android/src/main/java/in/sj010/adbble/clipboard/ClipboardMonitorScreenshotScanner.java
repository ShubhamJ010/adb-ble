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

final class ClipboardMonitorScreenshotScanner {
    private final ClipboardMonitorState state;
    private final ClipboardMonitorContentReader contentReader;
    private final ClipboardMonitorScreenshotCursor screenshotCursor;

    final Runnable screenshotCheckRunnable;

    ClipboardMonitorScreenshotScanner(ClipboardMonitorState state,
                                      ClipboardMonitorContentReader contentReader,
                                      ClipboardMonitorScreenshotCursor screenshotCursor) {
        this.state = state;
        this.contentReader = contentReader;
        this.screenshotCursor = screenshotCursor;
        this.screenshotCheckRunnable = () -> state.ioExecutor.execute(this::checkRecentScreenshots);
    }

    static ClipboardMonitorState.ScreenshotColumns screenshotColumns(Cursor cursor) {
        ClipboardMonitorState.ScreenshotColumns cols = new ClipboardMonitorState.ScreenshotColumns();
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
    List<ClipboardMonitorState.ScreenshotCandidate> readRecentScreenshotCandidates(long sinceSec) {
        List<ClipboardMonitorState.ScreenshotCandidate> candidates = new ArrayList<>();
        try (Cursor cursor = contentReader.queryRecentScreenshotsCursor(
                ClipboardMonitorScreenshotCursor.screenshotProjection(), sinceSec)) {
            if (cursor == null) return candidates;
            ClipboardMonitorState.ScreenshotColumns cols = screenshotColumns(cursor);
            int checked = 0;
            while (cursor.moveToNext() && checked < 5) {
                checked++;
                ClipboardMonitorState.ScreenshotCandidate cand = screenshotCursor.readScreenshotRow(cursor, cols);
                if (cand != null) candidates.add(cand);
            }
        } catch (Throwable t) {
            Log.w(ClipboardMonitorState.TAG, "Failed querying MediaStore screenshots", t);
        }
        return candidates;
    }
    void deliverScreenshot(ClipboardMonitorState.ScreenshotCandidate cand) {
        Uri uri = ContentUris.withAppendedId(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, cand.id);
        ClipboardMonitor.StagedImage staged = contentReader.streamUriToClipFile(uri, cand.mimeType);
        if (staged == null) return;
        state.recordSeenScreenshotId(cand.id);
        if (ClipboardEchoGuard.get().isRecentSha(staged.sha256)
                || staged.sha256.equalsIgnoreCase(state.lastScreenshotSha256)) {
            //noinspection ResultOfMethodCallIgnored
            FileOps.delete(staged.file);
            return;
        }
        state.lastScreenshotSha256 = staged.sha256;
        Log.i(ClipboardMonitorState.TAG, "New OEM screenshot captured (" + cand.displayName + ", " + staged.sizeBytes
                + " bytes, sha=" + staged.sha256.substring(0, Math.min(8, staged.sha256.length())) + ")");
        if (state.imageListener != null) {
            state.imageListener.onImageChanged(staged.file, staged.sizeBytes, cand.mimeType,
                    staged.sha256, ClipItem.ORIGIN_SCREENSHOT, cand.displayName);
        }
    }
    void checkRecentScreenshots() {
        if (!state.macConnected || !state.autoSyncScreenshotsEnabled) return;
        long sinceSec = Math.max(0L, state.monitorStartTimeSec - 2L);
        List<ClipboardMonitorState.ScreenshotCandidate> candidates = readRecentScreenshotCandidates(sinceSec);
        // Process oldest unseen -> newest unseen so rapid bursts arrive in order (Y -> Z).
        for (int i = candidates.size() - 1; i >= 0; i--) {
            deliverScreenshot(candidates.get(i));
        }
    }
}
