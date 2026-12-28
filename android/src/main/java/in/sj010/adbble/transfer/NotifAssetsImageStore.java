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
abstract class NotifAssetsImageStore extends NotifAssetsContactPhoto {
    // MARK: - Bitmap & presence inspection helpers

    StatusBarNotification findActiveNotification(String notifKey) {
        if (notifKey == null || activeNotifications == null) return null;
        try {
            StatusBarNotification[] notifs = activeNotifications.get();
            if (notifs == null) return null;
            for (StatusBarNotification sbn : notifs) {
                if (sbn != null && notifKey.equals(sbn.getKey())) {
                    return sbn;
                }
            }
        } catch (Throwable ignored) {
        }
        return null;
    }
    /** Keeps the newest `maxFiles` entries in a cache directory. */
    public static void pruneDir(File dir, int maxFiles) {
        if (dir == null) return;
        File[] files = dir.listFiles();
        if (files == null || files.length <= maxFiles) return;
        Arrays.sort(files, (a, b) -> Long.compare(b.lastModified(), a.lastModified()));
        for (int i = maxFiles; i < files.length; i++) {
            //noinspection ResultOfMethodCallIgnored
            FileOps.delete(files[i]);
        }
    }
    static void writeScaledImage(File out, Bitmap src, boolean ownsSrc, int maxDim,
                                         Bitmap.CompressFormat format, int quality, int keepCount)
            throws Exception {
        File dir = out.getParentFile();
        if (dir != null && !dir.exists()) FileOps.mkdirs(dir);
        Bitmap scaled = scaleBitmapMax(src, maxDim);
        try (FileOutputStream fos = new FileOutputStream(out)) {
            scaled.compress(format, quality, fos);
        } finally {
            if (scaled != src) {
                scaled.recycle();
            }
            if (ownsSrc) {
                src.recycle();
            }
        }
        pruneDir(dir, keepCount);
    }
    static final class BitmapResult {
        final Bitmap bitmap;
        final boolean owned;

        BitmapResult(Bitmap bitmap, boolean owned) {
            this.bitmap = bitmap;
            this.owned = owned;
        }
    }
    /** Writes one freshly decoded bitmap to its cache file; recycles only what it owns. */
    static void store(File out, BitmapResult res, int maxDim,
                              Bitmap.CompressFormat format, int keepCount) {
        if (res == null || res.bitmap == null) return;
        try {
            writeScaledImage(out, res.bitmap, res.owned, maxDim, format, IMAGE_QUALITY, keepCount);
        } catch (Throwable t) {
            if (res.owned) res.bitmap.recycle();
        }
    }
    static BitmapResult iconToBitmapResult(Context context, Icon icon) {
        if (icon == null) return null;
        Drawable d = icon.loadDrawable(context);
        if (d == null) return null;
        if (d instanceof BitmapDrawable && ((BitmapDrawable) d).getBitmap() != null) {
            return new BitmapResult(((BitmapDrawable) d).getBitmap(), false);
        }
        int w = Math.max(1, d.getIntrinsicWidth() > 0 ? d.getIntrinsicWidth() : 128);
        int h = Math.max(1, d.getIntrinsicHeight() > 0 ? d.getIntrinsicHeight() : 128);
        Bitmap bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888);
        Canvas canvas = new Canvas(bmp);
        d.setBounds(0, 0, w, h);
        d.draw(canvas);
        return new BitmapResult(bmp, true);
    }
    BitmapResult extractNotifImageBitmap(Bundle extras) {
        Object pic = extras.get(Notification.EXTRA_PICTURE);
        if (pic instanceof Bitmap) return new BitmapResult((Bitmap) pic, false);
        Object iconObj = extras.get(Notification.EXTRA_LARGE_ICON_BIG);
        if (iconObj instanceof Icon) return iconToBitmapResult(context, (Icon) iconObj);
        if (iconObj instanceof Bitmap) return new BitmapResult((Bitmap) iconObj, false);
        return null;
    }
    // MARK: - On-demand materialization (called by AssetStore on Mac fetch)

    public void materializeNotifImage(String key) {
        File out = notifImageFile(key);
        if (out.exists()) return;
        String notifKey;
        synchronized (notifImagesLock()) {
            notifKey = pendingNotifImages.get(key);
        }
        StatusBarNotification sbn = findActiveNotification(notifKey);
        if (sbn == null || sbn.getNotification() == null || sbn.getNotification().extras == null) return;
        store(out, extractNotifImageBitmap(sbn.getNotification().extras), NOTIF_IMAGE_MAX_PX,
                Bitmap.CompressFormat.JPEG, NOTIF_IMAGE_KEEP);
    }
    // MARK: - Shared encode / prune helpers

    static Bitmap.CompressFormat webpFormat() {
        return Build.VERSION.SDK_INT >= Build.VERSION_CODES.R
                ? Bitmap.CompressFormat.WEBP_LOSSY
                : Bitmap.CompressFormat.WEBP;
    }
}
