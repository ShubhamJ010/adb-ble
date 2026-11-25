package in.sj010.adbble.transfer;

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
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Parcelable;
import android.provider.ContactsContract;
import android.service.notification.StatusBarNotification;
import android.util.Log;

import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.Arrays;
import java.util.function.Supplier;

/**
 * Caches the binary artwork that rides alongside forwarded notifications:
 * BigPicture images, sender photos, and album art. Kept separate from
 * {@link NotificationForwarder} so capture logic stays readable and the cache
 * policy (max size, pruning) lives in one place.
 */
public final class NotifAssets {
    private static final String TAG = "NotifAssets";

    private static final char[] HEX = "0123456789abcdef".toCharArray();

    private static final String DIR_NOTIF_IMAGES = "notif_images";
    private static final String DIR_CONTACT_PHOTOS = "contact_photos";
    private static final String DIR_ALBUM_ART = "album_art";

    private static final int NOTIF_IMAGE_MAX_PX = 640;
    private static final int CONTACT_PHOTO_MAX_PX = 128;
    private static final int ALBUM_ART_MAX_PX = 160;
    private static final int NOTIF_IMAGE_KEEP = 20;
    private static final int CONTACT_PHOTO_KEEP = 50;
    private static final int ALBUM_ART_KEEP = 30;

    private final Context context;
    private final Supplier<StatusBarNotification[]> activeNotifications;

    public NotifAssets(Context context, Supplier<StatusBarNotification[]> activeNotifications) {
        this.context = context;
        this.activeNotifications = activeNotifications;
    }

    // MARK: - Cache lookups

    public File notifImageFile(String key) {
        return cacheFile(DIR_NOTIF_IMAGES, key, ".png");
    }

    public File contactPhotoFile(String hash) {
        return cacheFile(DIR_CONTACT_PHOTOS, hash, ".png");
    }

    public File albumArtFile(String hash) {
        return cacheFile(DIR_ALBUM_ART, hash, ".jpg");
    }

    private File cacheFile(String dirName, String key, String ext) {
        return new File(new File(context.getCacheDir(), dirName), key + ext);
    }

    // MARK: - Notification images

    /** Caches `EXTRA_PICTURE` / large icon for a notification; returns the cache key. */
    public String notifImage(Bundle extras, String notifKey) {
        try {
            Bitmap bmp = null;
            Object pic = extras.get(Notification.EXTRA_PICTURE);
            if (pic instanceof Bitmap) {
                bmp = (Bitmap) pic;
            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                Object iconObj = extras.get(Notification.EXTRA_LARGE_ICON_BIG);
                if (iconObj instanceof Icon) bmp = iconToBitmap(context, (Icon) iconObj);
                else if (iconObj instanceof Bitmap) bmp = (Bitmap) iconObj;
            }
            if (bmp == null) return null;
            String key = sha1Short(notifKey + ":" + bmp.getWidth() + "x" + bmp.getHeight());
            File out = notifImageFile(key);
            if (!out.exists()) {
                File dir = out.getParentFile();
                if (dir != null && !dir.exists()) dir.mkdirs();
                try (FileOutputStream fos = new FileOutputStream(out)) {
                    scaleBitmapMax(bmp, NOTIF_IMAGE_MAX_PX)
                            .compress(Bitmap.CompressFormat.PNG, 88, fos);
                }
                pruneDir(dir, NOTIF_IMAGE_KEEP);
            }
            return key;
        } catch (Throwable t) {
            return null;
        }
    }

    // MARK: - Contact photos

    /** Caches the sender photo carried in a messaging notification; returns its hash. */
    public String contactPhoto(Bundle extras, String senderName) {
        if (senderName == null || senderName.isEmpty()) return null;
        String hash = sha1Short(senderName);
        File out = contactPhotoFile(hash);
        if (out.exists()) return hash;

        try {
            Bitmap bmp = null;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                Person sender = lastSenderPerson(extras);
                if (sender != null && sender.getIcon() != null) {
                    bmp = iconToBitmap(context, sender.getIcon());
                }
            }
            if (bmp == null) {
                Object large = extras.get(Notification.EXTRA_LARGE_ICON);
                if (large instanceof Bitmap) bmp = (Bitmap) large;
                else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && large instanceof Icon) {
                    bmp = iconToBitmap(context, (Icon) large);
                }
            }
            if (bmp != null) {
                writeContactPhoto(out, bmp);
                return hash;
            }
        } catch (Throwable ignored) {
        }
        return null;
    }

    /** Resolves a caller photo from Contacts by phone number; returns its hash. */
    public String contactPhotoByLookup(String name, String number) {
        if (!canReadContacts()) return null;
        String hash = sha1Short(name);
        File out = contactPhotoFile(hash);
        if (out.exists()) return hash;
        try {
            Uri uri = Uri.withAppendedPath(ContactsContract.PhoneLookup.CONTENT_FILTER_URI,
                    Uri.encode(number));
            try (Cursor c = resolver().query(uri,
                    new String[]{ContactsContract.PhoneLookup.PHOTO_URI}, null, null, null)) {
                if (c == null || !c.moveToFirst()) return null;
                String photoUri = c.getString(0);
                if (photoUri == null) return null;
                try (InputStream is = resolver().openInputStream(Uri.parse(photoUri))) {
                    if (is == null) return null;
                    Bitmap bmp = BitmapFactory.decodeStream(is);
                    if (bmp == null) return null;
                    writeContactPhoto(out, bmp);
                    return hash;
                }
            }
        } catch (Throwable ignored) {
            return null;
        }
    }

    private void writeContactPhoto(File out, Bitmap bmp) throws Exception {
        File dir = out.getParentFile();
        if (dir != null && !dir.exists()) dir.mkdirs();
        try (FileOutputStream fos = new FileOutputStream(out)) {
            scaleBitmapMax(bmp, CONTACT_PHOTO_MAX_PX)
                    .compress(Bitmap.CompressFormat.PNG, 90, fos);
        }
        pruneDir(dir, CONTACT_PHOTO_KEEP);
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

    private static Person lastSenderPerson(Bundle extras) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) return null;
        Parcelable[] messages = extras.getParcelableArray(Notification.EXTRA_MESSAGES);
        if (messages == null || messages.length == 0) return null;
        Object last = messages[messages.length - 1];
        if (!(last instanceof Bundle)) return null;
        Object person = ((Bundle) last).getParcelable("sender_person");
        return person instanceof Person ? (Person) person : null;
    }

    private boolean canReadContacts() {
        return context.checkSelfPermission("android.permission.READ_CONTACTS")
                == PackageManager.PERMISSION_GRANTED;
    }

    private ContentResolver resolver() {
        return context.getContentResolver();
    }

    // MARK: - Album art

    /** Caches album art from metadata (bitmap, URI, or transport notification). */
    public String albumArt(MediaMetadata meta, String pkg, String track, String artist) {
        try {
            String hash = sha1Short(pkg + ":" + track + ":" + artist);
            File out = albumArtFile(hash);
            if (out.exists()) return hash;

            Bitmap bmp = albumArtBitmap(meta, pkg);
            if (bmp == null) return null;

            File dir = out.getParentFile();
            if (dir != null && !dir.exists()) dir.mkdirs();
            try (FileOutputStream fos = new FileOutputStream(out)) {
                scaleBitmapMax(bmp, ALBUM_ART_MAX_PX)
                        .compress(Bitmap.CompressFormat.JPEG, 85, fos);
            }
            pruneDir(dir, ALBUM_ART_KEEP);
            return hash;
        } catch (Throwable t) {
            return null;
        }
    }

    private Bitmap albumArtBitmap(MediaMetadata meta, String pkg) {
        if (meta != null) {
            try {
                Bitmap bmp = meta.getBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART);
                if (bmp == null) bmp = meta.getBitmap(MediaMetadata.METADATA_KEY_ART);
                if (bmp != null) return bmp;
            } catch (Throwable ignored) {
            }
            String uriStr = meta.getString(MediaMetadata.METADATA_KEY_ALBUM_ART_URI);
            if (uriStr == null || uriStr.isEmpty()) {
                uriStr = meta.getString(MediaMetadata.METADATA_KEY_ART_URI);
            }
            if (uriStr != null && !uriStr.isEmpty()) {
                Bitmap bmp = decodeSampledUriBitmap(Uri.parse(uriStr), ALBUM_ART_MAX_PX);
                if (bmp != null) return bmp;
            }
        }
        return transportNotificationBitmap(pkg);
    }

    /** Fallback for apps that only surface artwork on their media notification. */
    private Bitmap transportNotificationBitmap(String pkg) {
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
                if (pic instanceof Bitmap) return (Bitmap) pic;
                Bitmap bmp = largeIconBitmap(extras);
                if (bmp != null) return bmp;
            }
        } catch (Throwable ignored) {
        }
        return null;
    }

    private Bitmap largeIconBitmap(Bundle extras) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            Object icon = extras.get(Notification.EXTRA_LARGE_ICON_BIG);
            if (icon == null) icon = extras.get(Notification.EXTRA_LARGE_ICON);
            if (icon instanceof Icon) return iconToBitmap(context, (Icon) icon);
            if (icon instanceof Bitmap) return (Bitmap) icon;
            return null;
        }
        Object icon = extras.get(Notification.EXTRA_LARGE_ICON);
        return icon instanceof Bitmap ? (Bitmap) icon : null;
    }

    /** Decodes a URI bitmap subsampled to roughly `targetDim`, avoiding multi-MB decodes. */
    private Bitmap decodeSampledUriBitmap(Uri uri, int targetDim) {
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

    // MARK: - Shared helpers

    /** Renders an icon to a bitmap, flattening vector/adaptive drawables. */
    public static Bitmap iconToBitmap(Context context, Icon icon) {
        if (icon == null || Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return null;
        Drawable d = icon.loadDrawable(context);
        if (d == null) return null;
        if (d instanceof BitmapDrawable && ((BitmapDrawable) d).getBitmap() != null) {
            return ((BitmapDrawable) d).getBitmap();
        }
        int w = Math.max(1, d.getIntrinsicWidth() > 0 ? d.getIntrinsicWidth() : 128);
        int h = Math.max(1, d.getIntrinsicHeight() > 0 ? d.getIntrinsicHeight() : 128);
        Bitmap bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888);
        Canvas canvas = new Canvas(bmp);
        d.setBounds(0, 0, w, h);
        d.draw(canvas);
        return bmp;
    }

    public static Bitmap scaleBitmapMax(Bitmap src, int maxDim) {
        int w = src.getWidth();
        int h = src.getHeight();
        if (w <= maxDim && h <= maxDim) return src;
        float ratio = Math.min((float) maxDim / w, (float) maxDim / h);
        return Bitmap.createScaledBitmap(src, Math.max(1, Math.round(w * ratio)),
                Math.max(1, Math.round(h * ratio)), true);
    }

    /** Keeps the newest `maxFiles` entries in a cache directory. */
    public static void pruneDir(File dir, int maxFiles) {
        if (dir == null) return;
        File[] files = dir.listFiles();
        if (files == null || files.length <= maxFiles) return;
        Arrays.sort(files, (a, b) -> Long.compare(b.lastModified(), a.lastModified()));
        for (int i = maxFiles; i < files.length; i++) {
            //noinspection ResultOfMethodCallIgnored
            files[i].delete();
        }
    }

    public static String sha1Short(String input) {
        try {
            byte[] dig = MessageDigest.getInstance("SHA-1")
                    .digest(input.getBytes(StandardCharsets.UTF_8));
            char[] out = new char[16];
            for (int i = 0; i < 8; i++) {
                int v = dig[i] & 0xFF;
                out[i * 2] = HEX[v >>> 4];
                out[i * 2 + 1] = HEX[v & 0x0F];
            }
            return new String(out);
        } catch (Throwable t) {
            return Integer.toHexString(input.hashCode());
        }
    }
}
