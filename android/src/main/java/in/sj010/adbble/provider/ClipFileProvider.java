package in.sj010.adbble.provider;

import android.content.ContentProvider;
import android.content.ContentValues;
import android.database.Cursor;
import android.database.MatrixCursor;
import android.net.Uri;
import android.os.Environment;
import android.os.ParcelFileDescriptor;
import android.provider.OpenableColumns;
import android.webkit.MimeTypeMap;
import java.io.File;
import java.io.FileNotFoundException;
import java.io.IOException;
import java.util.Locale;

/**
 * Headless ContentProvider exposing synced image clips to external apps.
 * Enables WhatsApp, Telegram, Gboard, Chrome, etc. to read image clips from clipboard.
 */
public class ClipFileProvider extends ContentProvider {
    public static final String AUTHORITY = "in.sj010.adbble.clipfiles";

    @Override
    public boolean onCreate() {
        return true;
    }

    @Override
    public ParcelFileDescriptor openFile(Uri uri, String mode) throws FileNotFoundException {
        if (getContext() == null) throw new FileNotFoundException("No context available");
        File file = resolveFile(uri);
        if (file == null || !file.isFile()) {
            throw new FileNotFoundException("File not found: " + uri);
        }
        return ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY);
    }

    @Override
    public String getType(Uri uri) {
        String path = uri.getPath();
        if (path != null) {
            if (path.startsWith("/shared/")) {
                return mimeTypeForName(uri.getLastPathSegment(), "application/octet-stream");
            }
            if (path.endsWith(".jpg") || path.endsWith(".jpeg")) return "image/jpeg";
            if (path.endsWith(".webp")) return "image/webp";
        }
        return "image/png";
    }

    @Override
    public Cursor query(Uri uri, String[] projection, String selection, String[] selectionArgs, String sortOrder) {
        File file = resolveFile(uri);
        if (file == null || !file.isFile()) return null;
        String[] cols = projection != null ? projection
                : new String[]{OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE};
        MatrixCursor cursor = new MatrixCursor(cols, 1);
        Object[] row = new Object[cols.length];
        for (int i = 0; i < cols.length; i++) {
            if (OpenableColumns.DISPLAY_NAME.equals(cols[i])) {
                row[i] = file.getName();
            } else if (OpenableColumns.SIZE.equals(cols[i])) {
                row[i] = file.length();
            }
        }
        cursor.addRow(row);
        return cursor;
    }

    private File resolveFile(Uri uri) {
        if (getContext() == null || uri == null) return null;
        String path = uri.getPath();
        if (path != null && path.startsWith("/shared/")) {
            String relative = path.substring("/shared/".length());
            if (relative.isEmpty()) return null;
            File root = Environment.getExternalStorageDirectory();
            File target = new File(root, relative);
            try {
                String rootCanon = root.getCanonicalPath();
                String targetCanon = target.getCanonicalPath();
                if (!targetCanon.startsWith(rootCanon + File.separator)) return null;
                return target;
            } catch (IOException e) {
                return null;
            }
        }
        String filename = uri.getLastPathSegment();
        if (filename == null || filename.contains("..") || filename.contains("/")) {
            return null;
        }
        return new File(new File(getContext().getCacheDir(), "clip_images"), filename);
    }

    public static String mimeTypeForName(String name, String fallback) {
        if (name != null) {
            int dot = name.lastIndexOf('.');
            if (dot >= 0 && dot + 1 < name.length()) {
                String ext = name.substring(dot + 1).toLowerCase(Locale.ROOT);
                String mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext);
                if (mime != null && !mime.isEmpty()) return mime;
            }
        }
        return fallback;
    }

    @Override
    public Uri insert(Uri uri, ContentValues values) {
        return null;
    }

    @Override
    public int delete(Uri uri, String selection, String[] selectionArgs) {
        return 0;
    }

    @Override
    public int update(Uri uri, ContentValues values, String selection, String[] selectionArgs) {
        return 0;
    }
}
