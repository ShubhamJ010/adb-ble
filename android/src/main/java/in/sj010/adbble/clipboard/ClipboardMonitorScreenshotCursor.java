package in.sj010.adbble.clipboard;

import android.database.Cursor;
import android.os.Build;
import android.os.Environment;
import android.provider.MediaStore;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Locale;

final class ClipboardMonitorScreenshotCursor {
    private final ClipboardMonitorState state;

    ClipboardMonitorScreenshotCursor(ClipboardMonitorState state) {
        this.state = state;
    }

    static boolean isOemScreenshot(String relativePath, String dataPath, String bucketName, String displayName) {
        String rel = relativePath != null ? relativePath.replace('\\', '/').toLowerCase(Locale.US) : "";
        String data = dataPath != null ? dataPath.replace('\\', '/').toLowerCase(Locale.US) : "";
        String bucket = bucketName != null ? bucketName.trim().toLowerCase(Locale.US) : "";
        String name = displayName != null ? displayName.trim().toLowerCase(Locale.US) : "";

        if (name.startsWith(".pending-") || rel.contains("download") || data.contains("/download/")) {
            return false;
        }

        String sysDir = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q
                ? Environment.DIRECTORY_SCREENSHOTS.toLowerCase(Locale.US)
                : "screenshots";
        if ("screenshots".equals(bucket) || bucket.equals(sysDir)) {
            return true;
        }

        for (String folder : ClipboardMonitorContentReader.oemScreenshotFolders()) {
            if (rel.contains(folder) || data.contains("/" + folder)) {
                return true;
            }
        }

        boolean inMediaRoot = rel.startsWith("pictures/") || rel.startsWith("dcim/")
                || data.contains("/pictures/") || data.contains("/dcim/");
        return inMediaRoot && name.startsWith("screenshot_");
    }
    static long cursorLong(Cursor cursor, int col, long fallback) {
        return col >= 0 ? cursor.getLong(col) : fallback;
    }
    static String cursorString(Cursor cursor, int col, String fallback) {
        return col >= 0 ? cursor.getString(col) : fallback;
    }
    ClipboardMonitorState.ScreenshotCandidate readScreenshotRow(
            Cursor cursor, ClipboardMonitorState.ScreenshotColumns cols) {
        long id = cursorLong(cursor, cols.id, -1L);
        if (id < 0 || state.isScreenshotSeen(id)) return null;
        int isPending = ClipboardMonitorContentReader.cursorInt(cursor, cols.pending, 0);
        String displayName = cursorString(cursor, cols.name, "");
        if (isPending == 1 || (displayName != null && displayName.startsWith(".pending-"))) {
            return null;
        }
        String relPath = cursorString(cursor, cols.rel, null);
        String dataPath = cursorString(cursor, cols.data, null);
        String bucket = cursorString(cursor, cols.bucket, null);
        if (!isOemScreenshot(relPath, dataPath, bucket, displayName)) return null;
        String mime = cursorString(cursor, cols.mime, "image/png");
        if (mime == null || !mime.startsWith("image/")) mime = "image/png";
        return new ClipboardMonitorState.ScreenshotCandidate(id, mime, displayName);
    }
    static String[] screenshotProjection() {
        List<String> proj = new ArrayList<>(Arrays.asList(
                MediaStore.Images.Media._ID,
                MediaStore.Images.Media.DISPLAY_NAME,
                MediaStore.Images.Media.MIME_TYPE,
                MediaStore.Images.Media.DATE_ADDED,
                MediaStore.Images.Media.DATA
        ));
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            proj.add(MediaStore.Images.Media.IS_PENDING);
            proj.add(MediaStore.Images.Media.RELATIVE_PATH);
            proj.add(MediaStore.Images.Media.BUCKET_DISPLAY_NAME);
        }
        return proj.toArray(new String[0]);
    }
}
