package in.sj010.adbble.transfer;

import android.app.Notification;
import android.app.Person;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.drawable.Icon;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.service.notification.StatusBarNotification;

import java.io.File;
import java.io.InputStream;

final class NotifAssetsContactMaterializer {
    private final NotifAssetsCache cache;
    private final NotifAssetsImageStore imageStore;

    NotifAssetsContactMaterializer(NotifAssetsCache cache, NotifAssetsImageStore imageStore) {
        this.cache = cache;
        this.imageStore = imageStore;
    }

    NotifAssetsImageStore.BitmapResult extractContactPhotoBitmap(Bundle extras) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            Person sender = NotifAssetsCache.lastSenderPerson(extras);
            if (sender != null && sender.getIcon() != null) {
                NotifAssetsImageStore.BitmapResult res = NotifAssetsImageStore.iconToBitmapResult(
                        cache.context, sender.getIcon());
                if (res != null) return res;
            }
        }
        Object large = extras.get(Notification.EXTRA_LARGE_ICON);
        if (large instanceof Bitmap) return new NotifAssetsImageStore.BitmapResult((Bitmap) large, false);
        if (large instanceof Icon) return NotifAssetsImageStore.iconToBitmapResult(cache.context, (Icon) large);
        return null;
    }
    void materializeContactPhoto(String hash) {
        File out = cache.contactPhotoFile(hash);
        if (out.exists()) return;
        NotifAssetsCache.ContactSource source;
        synchronized (cache.contactPhotosLock()) {
            source = cache.pendingContactPhotos.get(hash);
        }
        if (source == null) return;

        NotifAssetsImageStore.BitmapResult res = null;
        try {
            res = resolveContactPhoto(source);
            NotifAssetsImageStore.store(out, res, NotifAssetsCache.CONTACT_PHOTO_MAX_PX,
                    NotifAssetsImageStore.webpFormat(), NotifAssetsCache.CONTACT_PHOTO_KEEP);
        } catch (Throwable t) {
            // Contact reads reach a content provider: any failure leaves the hash
            // pending, so the next Mac fetch retries it.
            if (res != null && res.owned) res.bitmap.recycle();
        }
    }
    private NotifAssetsImageStore.BitmapResult resolveContactPhoto(NotifAssetsCache.ContactSource source)
            throws Exception {
        if (source.notifKey != null) {
            StatusBarNotification sbn = imageStore.findActiveNotification(source.notifKey);
            if (sbn != null && sbn.getNotification() != null && sbn.getNotification().extras != null) {
                return extractContactPhotoBitmap(sbn.getNotification().extras);
            }
            return null;
        }
        if (source.number == null || !cache.canReadContacts()) return null;
        String photoUri = cache.queryContactPhotoUri(source.number);
        if (photoUri == null) return null;
        try (InputStream is = cache.resolver().openInputStream(Uri.parse(photoUri))) {
            if (is == null) return null;
            Bitmap bmp = BitmapFactory.decodeStream(is);
            return bmp != null ? new NotifAssetsImageStore.BitmapResult(bmp, true) : null;
        }
    }
    NotifAssetsImageStore.BitmapResult largeIconBitmap(Bundle extras) {
        Object icon = extras.get(Notification.EXTRA_LARGE_ICON_BIG);
        if (icon == null) icon = extras.get(Notification.EXTRA_LARGE_ICON);
        if (icon instanceof Icon) return NotifAssetsImageStore.iconToBitmapResult(cache.context, (Icon) icon);
        if (icon instanceof Bitmap) return new NotifAssetsImageStore.BitmapResult((Bitmap) icon, false);
        return null;
    }
    /** Fallback for apps that only surface artwork on their media notification. */
    NotifAssetsImageStore.BitmapResult transportNotificationBitmap(String pkg) {
        if (pkg == null || pkg.isEmpty()) return null;
        try {
            StatusBarNotification[] notifs = cache.activeNotifications != null
                    ? cache.activeNotifications.get() : null;
            if (notifs == null) return null;
            for (StatusBarNotification sbn : notifs) {
                if (sbn == null || !pkg.equals(sbn.getPackageName())) continue;
                Notification n = sbn.getNotification();
                if (n == null || n.extras == null) continue;
                Bundle extras = n.extras;
                Object pic = extras.get(Notification.EXTRA_PICTURE);
                if (pic instanceof Bitmap) return new NotifAssetsImageStore.BitmapResult((Bitmap) pic, false);
                NotifAssetsImageStore.BitmapResult res = largeIconBitmap(extras);
                if (res != null) return res;
            }
        } catch (Throwable ignored) {
        }
        return null;
    }
}
