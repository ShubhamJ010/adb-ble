package in.sj010.adbble.receiver;

import android.content.BroadcastReceiver;
import android.content.ContentValues;
import android.content.Context;
import android.content.Intent;
import android.net.Uri;
import android.os.Build;
import android.os.Environment;
import android.provider.MediaStore;
import android.util.Log;
import android.widget.Toast;

import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.io.OutputStream;

/**
 * Receiver handling the "Save to Downloads" action from image notifications.
 */
public class SaveImageReceiver extends BroadcastReceiver {
    private static final String TAG = "SaveImageReceiver";
    public static final String ACTION_SAVE_DOWNLOAD = "in.sj010.adbble.SAVE_IMAGE_DOWNLOAD";
    public static final String EXTRA_FILE_PATH = "extra_file_path";
    public static final String EXTRA_MIME_TYPE = "extra_mime_type";

    @Override
    public void onReceive(Context context, Intent intent) {
        if (!ACTION_SAVE_DOWNLOAD.equals(intent.getAction())) return;
        String path = intent.getStringExtra(EXTRA_FILE_PATH);
        String filenameExtra = intent.getStringExtra("filename");
        String mime = intent.getStringExtra(EXTRA_MIME_TYPE);

        File source = null;
        if (path != null) {
            source = new File(path);
        } else if (filenameExtra != null) {
            File dir = new File(context.getCacheDir(), "clip_images");
            source = new File(dir, filenameExtra);
        }

        if (source == null || !source.exists()) {
            Log.w(TAG, "Image source file not found: " + (source != null ? source.getAbsolutePath() : "null"));
            try { Toast.makeText(context, "Image file not found", Toast.LENGTH_SHORT).show(); } catch (Throwable ignored) {}
            return;
        }

        if (mime == null || mime.isEmpty()) mime = "image/png";
        String ext = mime.contains("jpeg") ? ".jpg" : (mime.contains("webp") ? ".webp" : ".png");
        String filename = "SyncedImage_" + System.currentTimeMillis() + ext;

        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                ContentValues values = new ContentValues();
                values.put(MediaStore.Downloads.DISPLAY_NAME, filename);
                values.put(MediaStore.Downloads.MIME_TYPE, mime);
                values.put(MediaStore.Downloads.IS_PENDING, 1);

                Uri uri = context.getContentResolver().insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values);
                if (uri != null) {
                    try (OutputStream os = context.getContentResolver().openOutputStream(uri);
                         InputStream is = new FileInputStream(source)) {
                        byte[] buf = new byte[8192];
                        int r;
                        while ((r = is.read(buf)) != -1) {
                            os.write(buf, 0, r);
                        }
                    }
                    values.clear();
                    values.put(MediaStore.Downloads.IS_PENDING, 0);
                    context.getContentResolver().update(uri, values, null, null);
                    Toast.makeText(context, "Saved to Downloads: " + filename, Toast.LENGTH_SHORT).show();
                    Log.i(TAG, "Saved image to MediaStore Downloads: " + filename);
                }
            } else {
                File destDir = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS);
                if (!destDir.exists()) destDir.mkdirs();
                File dest = new File(destDir, filename);
                try (InputStream is = new FileInputStream(source);
                     OutputStream os = new FileOutputStream(dest)) {
                    byte[] buf = new byte[8192];
                    int r;
                    while ((r = is.read(buf)) != -1) {
                        os.write(buf, 0, r);
                    }
                }
                Toast.makeText(context, "Saved to Downloads: " + filename, Toast.LENGTH_SHORT).show();
                Log.i(TAG, "Saved image to legacy Downloads: " + filename);
            }
        } catch (Throwable t) {
            Log.e(TAG, "Failed saving image to Downloads", t);
            Toast.makeText(context, "Failed saving image: " + t.getMessage(), Toast.LENGTH_SHORT).show();
        }
    }
}
