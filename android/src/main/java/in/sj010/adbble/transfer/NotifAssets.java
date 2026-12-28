package in.sj010.adbble.transfer;

import in.sj010.adbble.FileOps;

import in.sj010.adbble.notify.NotificationForwarder;

import android.app.Notification;
import android.app.Person;
import android.content.ContentResolver;
import android.content.Context;
import android.content.pm.PackageManager;
import android.database.Cursor;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.Canvas;
import android.graphics.drawable.BitmapDrawable;
import android.graphics.drawable.Drawable;
import android.graphics.drawable.Icon;
import android.media.MediaMetadata;
import android.media.session.MediaController;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Parcelable;
import android.provider.CallLog;
import android.provider.ContactsContract;
import android.service.notification.StatusBarNotification;

import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.Arrays;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.function.Supplier;

/**
 * Resolves and caches binary artwork that rides alongside forwarded notifications:
 * BigPicture images, sender photos, and album art. Keys/hashes are computed lazily
 * when notifications/media change; bitmaps are scaled, compressed, and written to
 * disk only when the Mac actually fetches the asset over HTTP or L2CAP.
 */
public final class NotifAssets extends NotifAssetsContactMaterializer {
    /** Decodes a URI bitmap subsampled to roughly `targetDim`, avoiding multi-MB decodes. */
    Bitmap decodeSampledUriBitmap(Uri uri, int targetDim) {
        try {
            BitmapFactory.Options bounds = new BitmapFactory.Options();
            bounds.inJustDecodeBounds = true;
            try (InputStream is = resolver().openInputStream(uri)) {
                if (is == null) return null;
                BitmapFactory.decodeStream(is, null, bounds);
            }
            int maxDim = Math.max(bounds.outWidth, bounds.outHeight);
            int sample = 1;
            while (maxDim / (sample * 2) >= targetDim) {
                sample *= 2;
            }
            BitmapFactory.Options opts = new BitmapFactory.Options();
            opts.inSampleSize = sample;
            try (InputStream is = resolver().openInputStream(uri)) {
                return is != null ? BitmapFactory.decodeStream(is, null, opts) : null;
            }
        } catch (Throwable ignored) {
            return null;
        }
    }
    BitmapResult albumArtBitmap(MediaMetadata meta, String pkg) {
        if (meta != null) {
            try {
                Bitmap bmp = meta.getBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART);
                if (bmp == null) bmp = meta.getBitmap(MediaMetadata.METADATA_KEY_ART);
                if (bmp != null) return new BitmapResult(bmp, false);
            } catch (Throwable ignored) {
            }
            String uriStr = meta.getString(MediaMetadata.METADATA_KEY_ALBUM_ART_URI);
            if (uriStr == null || uriStr.isEmpty()) {
                uriStr = meta.getString(MediaMetadata.METADATA_KEY_ART_URI);
            }
            if (uriStr != null && !uriStr.isEmpty()) {
                Bitmap bmp = decodeSampledUriBitmap(Uri.parse(uriStr), ALBUM_ART_MAX_PX);
                if (bmp != null) return new BitmapResult(bmp, true);
            }
        }
        return transportNotificationBitmap(pkg);
    }
    public void materializeAlbumArt(String hash) {
        File out = albumArtFile(hash);
        if (out.exists()) return;
        AlbumArtSource source;
        synchronized (albumArtLock()) {
            source = pendingAlbumArt.get(hash);
        }
        if (source == null) return;

        MediaMetadata meta = null;
        MediaController mc = activeMediaController != null ? activeMediaController.get() : null;
        if (mc != null && source.pkg.equals(mc.getPackageName())) {
            meta = mc.getMetadata();
        }
        store(out, albumArtBitmap(meta, source.pkg), ALBUM_ART_MAX_PX,
                Bitmap.CompressFormat.JPEG, ALBUM_ART_KEEP);
    }
    // MARK: - Contacts helpers

    /** Most recent outgoing number placed within 30s (OFFHOOK omits it on modern Android). */
    public String lastOutgoingNumber() {
        if (context.checkSelfPermission("android.permission.READ_CALL_LOG")
                != PackageManager.PERMISSION_GRANTED) {
            return "";
        }
        try (Cursor c = resolver().query(
                CallLog.Calls.CONTENT_URI,
                new String[]{CallLog.Calls.NUMBER, CallLog.Calls.DATE},
                CallLog.Calls.TYPE + " = ?",
                new String[]{String.valueOf(CallLog.Calls.OUTGOING_TYPE)},
                CallLog.Calls.DATE + " DESC LIMIT 1")) {
            if (c != null && c.moveToFirst()) {
                long when = c.getLong(1);
                String num = c.getString(0);
                if (num != null && !num.isEmpty() && System.currentTimeMillis() - when <= 30_000L) {
                    return num;
                }
            }
        } catch (Throwable ignored) {
        }
        return "";
    }
    /** Contact display name for a number, falling back to the number itself. */
    public String contactName(String number) {
        if (!canReadContacts()) return number;
        try {
            Uri uri = Uri.withAppendedPath(ContactsContract.PhoneLookup.CONTENT_FILTER_URI,
                    Uri.encode(number));
            try (Cursor c = resolver().query(uri,
                    new String[]{ContactsContract.PhoneLookup.DISPLAY_NAME}, null, null, null)) {
                if (c != null && c.moveToFirst()) {
                    String name = c.getString(0);
                    if (name != null && !name.isEmpty()) return name;
                }
            }
        } catch (Throwable ignored) {
        }
        return number;
    }
    public NotifAssets(Context context, Supplier<StatusBarNotification[]> activeNotifications) {
        this(context, activeNotifications, null);
    }
    public NotifAssets(Context context,
                       Supplier<StatusBarNotification[]> activeNotifications,
                       Supplier<MediaController> activeMediaController) {
        this.context = context;
        this.activeNotifications = activeNotifications;
        this.activeMediaController = activeMediaController;
    }
}
