package in.sj010.adbble.transfer;

import android.content.ContentResolver;
import android.content.Context;
import android.database.Cursor;
import android.net.Uri;
import android.os.Environment;
import android.provider.OpenableColumns;
import android.os.SystemClock;
import android.util.Log;

import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.text.SimpleDateFormat;
import java.util.ArrayList;
import java.util.Date;
import java.util.List;
import java.util.Locale;
import java.util.UUID;

/**
 * One Share Sheet batch held for the Mac (ADR-008).
 *
 * Metadata lives in RAM; bytes never do. A URI that already points inside
 * `/sdcard` is kept as a path (zero copy); anything else is streamed once into
 * app cache. A new share replaces the old one and deletes its staged copies,
 * which is the whole queue: one slot, no growth.
 */


public final class ShareStore extends ShareStoreStaging {

    /**
     * Absolute `/sdcard` path for a URI, or null when it must be copied.
     * MediaStore rows keep their `_data` column for an app with all-files
     * access, which is exactly what this app asks for.
     */
    public static String sdcardPath(Context context, Uri uri) {
        String path = null;
        if ("file".equals(uri.getScheme())) {
            path = uri.getPath();
        } else if (ContentResolver.SCHEME_CONTENT.equals(uri.getScheme())) {
            try (Cursor cursor = context.getContentResolver().query(
                    uri, new String[]{"_data"}, null, null, null)) {
                if (cursor != null && cursor.moveToFirst() && !cursor.isNull(0)) {
                    path = cursor.getString(0);
                }
            } catch (Throwable ignored) {
            }
        }
        if (path == null || path.isEmpty()) return null;
        try {
            File root = Environment.getExternalStorageDirectory();
            String rootPath = root.getCanonicalPath();
            File file = new File(path);
            String canonical = file.getCanonicalPath();
            if (canonical.startsWith(rootPath + File.separator) && file.isFile()) {
                return canonical;
            }
        } catch (Throwable ignored) {
        }
        return null;
    }

    public ShareStore(Context context) {
        this.context = context.getApplicationContext();
    }

}
