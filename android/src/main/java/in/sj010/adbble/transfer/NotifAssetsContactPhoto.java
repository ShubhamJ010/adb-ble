package in.sj010.adbble.transfer;

import android.app.Notification;
import android.content.pm.PackageManager;
import android.database.Cursor;
import android.graphics.Bitmap;
import android.graphics.drawable.Icon;
import android.media.MediaMetadata;
import android.net.Uri;
import android.os.Bundle;
import android.provider.CallLog;
import android.provider.ContactsContract;
import android.service.notification.StatusBarNotification;

final class NotifAssetsContactPhoto {
    private final NotifAssetsCache cache;

    NotifAssetsContactPhoto(NotifAssetsCache cache) {
        this.cache = cache;
    }

    /** Checks if a caller has a contact photo URI and records it for on-demand encoding. */
    String prepareContactPhotoByLookup(String name, String number) {
        if (!cache.canReadContacts() || name == null || name.isEmpty() || number == null || number.isEmpty()) {
            return null;
        }
        String hash = NotifAssetsCache.sha1Short(name);
        if (cache.contactPhotoFile(hash).exists()) return hash;
        try {
            if (cache.queryContactPhotoUri(number) == null) return null;
            synchronized (cache.contactPhotosLock()) {
                cache.pendingContactPhotos.put(hash, NotifAssetsCache.ContactSource.forNumber(number));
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
        if (pkg == null || pkg.isEmpty() || cache.activeNotifications == null) return false;
        try {
            StatusBarNotification[] notifs = cache.activeNotifications.get();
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
    String prepareAlbumArtHash(MediaMetadata meta, String pkg, String track, String artist) {
        if (pkg == null) return null;
        try {
            String hash = NotifAssetsCache.sha1Short(pkg + ":" + track + ":" + artist);
            if (cache.albumArtFile(hash).exists()) return hash;
            if (!hasAlbumArtSource(meta, pkg)) return null;
            synchronized (cache.albumArtLock()) {
                cache.pendingAlbumArt.put(hash, new NotifAssetsCache.AlbumArtSource(pkg, track, artist));
            }
            return hash;
        } catch (Throwable t) {
            return null;
        }
    }
    static Bitmap scaleBitmapMax(Bitmap src, int maxDim) {
        int w = src.getWidth();
        int h = src.getHeight();
        if (w <= maxDim && h <= maxDim) return src;
        float ratio = Math.min((float) maxDim / w, (float) maxDim / h);
        return Bitmap.createScaledBitmap(src, Math.max(1, Math.round(w * ratio)),
                Math.max(1, Math.round(h * ratio)), true);
    }

    /** Most recent outgoing number placed within 30s (OFFHOOK omits it on modern Android). */
    String lastOutgoingNumber() {
        if (cache.context.checkSelfPermission("android.permission.READ_CALL_LOG")
                != PackageManager.PERMISSION_GRANTED) {
            return "";
        }
        try (Cursor c = cache.resolver().query(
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
    String contactName(String number) {
        if (!cache.canReadContacts()) return number;
        try {
            Uri uri = Uri.withAppendedPath(ContactsContract.PhoneLookup.CONTENT_FILTER_URI,
                    Uri.encode(number));
            try (Cursor c = cache.resolver().query(uri,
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
}
