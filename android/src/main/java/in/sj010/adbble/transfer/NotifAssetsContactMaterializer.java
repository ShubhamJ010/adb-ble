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
abstract class NotifAssetsContactMaterializer extends NotifAssetsImageStore {
    BitmapResult extractContactPhotoBitmap(Bundle extras) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            Person sender = lastSenderPerson(extras);
            if (sender != null && sender.getIcon() != null) {
                BitmapResult res = iconToBitmapResult(context, sender.getIcon());
                if (res != null) return res;
            }
        }
        Object large = extras.get(Notification.EXTRA_LARGE_ICON);
        if (large instanceof Bitmap) return new BitmapResult((Bitmap) large, false);
        if (large instanceof Icon) return iconToBitmapResult(context, (Icon) large);
        return null;
    }
    public void materializeContactPhoto(String hash) {
        File out = contactPhotoFile(hash);
        if (out.exists()) return;
        ContactSource source;
        synchronized (contactPhotosLock()) {
            source = pendingContactPhotos.get(hash);
        }
        if (source == null) return;

        BitmapResult res = null;
        try {
            res = resolveContactPhoto(source);
            store(out, res, CONTACT_PHOTO_MAX_PX, webpFormat(), CONTACT_PHOTO_KEEP);
        } catch (Throwable t) {
            // Contact reads reach a content provider: any failure leaves the hash
            // pending, so the next Mac fetch retries it.
            if (res != null && res.owned) res.bitmap.recycle();
        }
    }
    private BitmapResult resolveContactPhoto(ContactSource source) throws Exception {
        if (source.notifKey != null) {
            StatusBarNotification sbn = findActiveNotification(source.notifKey);
            if (sbn != null && sbn.getNotification() != null && sbn.getNotification().extras != null) {
                return extractContactPhotoBitmap(sbn.getNotification().extras);
            }
            return null;
        }
        if (source.number == null || !canReadContacts()) return null;
        String photoUri = queryContactPhotoUri(source.number);
        if (photoUri == null) return null;
        try (InputStream is = resolver().openInputStream(Uri.parse(photoUri))) {
            if (is == null) return null;
            Bitmap bmp = BitmapFactory.decodeStream(is);
            return bmp != null ? new BitmapResult(bmp, true) : null;
        }
    }
    BitmapResult largeIconBitmap(Bundle extras) {
        Object icon = extras.get(Notification.EXTRA_LARGE_ICON_BIG);
        if (icon == null) icon = extras.get(Notification.EXTRA_LARGE_ICON);
        if (icon instanceof Icon) return iconToBitmapResult(context, (Icon) icon);
        if (icon instanceof Bitmap) return new BitmapResult((Bitmap) icon, false);
        return null;
    }
    /** Fallback for apps that only surface artwork on their media notification. */
    BitmapResult transportNotificationBitmap(String pkg) {
        if (pkg == null || pkg.isEmpty()) return null;
        try {
            StatusBarNotification[] notifs = activeNotifications != null
                    ? activeNotifications.get() : null;
            if (notifs == null) return null;
            for (StatusBarNotification sbn : notifs) {
                if (sbn == null || !pkg.equals(sbn.getPackageName())) continue;
                Notification n = sbn.getNotification();
                if (n == null || n.extras == null) continue;
                Bundle extras = n.extras;
                Object pic = extras.get(Notification.EXTRA_PICTURE);
                if (pic instanceof Bitmap) return new BitmapResult((Bitmap) pic, false);
                BitmapResult res = largeIconBitmap(extras);
                if (res != null) return res;
            }
        } catch (Throwable ignored) {
        }
        return null;
    }
}
