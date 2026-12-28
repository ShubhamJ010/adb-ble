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
abstract class NotifAssetsContactPhoto extends NotifAssetsCache {
    /** Checks if a caller has a contact photo URI and records it for on-demand encoding. */
    public String prepareContactPhotoByLookup(String name, String number) {
        if (!canReadContacts() || name == null || name.isEmpty() || number == null || number.isEmpty()) {
            return null;
        }
        String hash = sha1Short(name);
        if (contactPhotoFile(hash).exists()) return hash;
        try {
            if (queryContactPhotoUri(number) == null) return null;
            synchronized (contactPhotosLock()) {
                pendingContactPhotos.put(hash, ContactSource.forNumber(number));
            }
            return hash;
        } catch (Throwable ignored) {
            return null;
        }
    }
    /** Presence check only: no decode, so it is cheap on the capture path. */
    static boolean extrasHasArtwork(Bundle extras) {
        if (extras.get(Notification.EXTRA_PICTURE) instanceof Bitmap) return true;
        Object icon = extras.get(Notification.EXTRA_LARGE_ICON_BIG);
        if (icon == null) icon = extras.get(Notification.EXTRA_LARGE_ICON);
        return icon instanceof Icon || icon instanceof Bitmap;
    }
    boolean hasTransportNotificationArtwork(String pkg) {
        if (pkg == null || pkg.isEmpty() || activeNotifications == null) return false;
        try {
            StatusBarNotification[] notifs = activeNotifications.get();
            if (notifs == null) return false;
            for (StatusBarNotification sbn : notifs) {
                if (sbn == null || !pkg.equals(sbn.getPackageName())) continue;
                Notification n = sbn.getNotification();
                if (n == null || n.extras == null) continue;
                if (extrasHasArtwork(n.extras)) return true;
            }
        } catch (RuntimeException e) {
            return false;
        }
        return false;
    }
    boolean hasAlbumArtSource(MediaMetadata meta, String pkg) {
        if (meta != null) {
            try {
                if (meta.getBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART) != null
                        || meta.getBitmap(MediaMetadata.METADATA_KEY_ART) != null) {
                    return true;
                }
            } catch (Throwable ignored) {
            }
            String uriStr = meta.getString(MediaMetadata.METADATA_KEY_ALBUM_ART_URI);
            if (uriStr == null || uriStr.isEmpty()) {
                uriStr = meta.getString(MediaMetadata.METADATA_KEY_ART_URI);
            }
            if (uriStr != null && !uriStr.isEmpty()) {
                return true;
            }
        }
        return hasTransportNotificationArtwork(pkg);
    }
    /** Checks if album art exists for the current track and records it for on-demand encoding. */
    public String prepareAlbumArtHash(MediaMetadata meta, String pkg, String track, String artist) {
        if (pkg == null) return null;
        try {
            String hash = sha1Short(pkg + ":" + track + ":" + artist);
            if (albumArtFile(hash).exists()) return hash;
            if (!hasAlbumArtSource(meta, pkg)) return null;
            synchronized (albumArtLock()) {
                pendingAlbumArt.put(hash, new AlbumArtSource(pkg, track, artist));
            }
            return hash;
        } catch (Throwable t) {
            return null;
        }
    }
    public static Bitmap scaleBitmapMax(Bitmap src, int maxDim) {
        int w = src.getWidth();
        int h = src.getHeight();
        if (w <= maxDim && h <= maxDim) return src;
        float ratio = Math.min((float) maxDim / w, (float) maxDim / h);
        return Bitmap.createScaledBitmap(src, Math.max(1, Math.round(w * ratio)),
                Math.max(1, Math.round(h * ratio)), true);
    }
}
