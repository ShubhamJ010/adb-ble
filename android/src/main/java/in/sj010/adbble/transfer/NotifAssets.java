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
public final class NotifAssets {
    private static final char[] HEX = "0123456789abcdef".toCharArray();

    private static final String DIR_NOTIF_IMAGES = "notif_images";
    private static final String DIR_CONTACT_PHOTOS = "contact_photos";
    private static final String DIR_ALBUM_ART = "album_art";

    private static final int NOTIF_IMAGE_MAX_PX = 480;
    private static final int CONTACT_PHOTO_MAX_PX = 128;
    private static final int ALBUM_ART_MAX_PX = 160;
    private static final int NOTIF_IMAGE_KEEP = 20;
    private static final int CONTACT_PHOTO_KEEP = 50;
    private static final int ALBUM_ART_KEEP = 30;
    private static final int IMAGE_QUALITY = 80;

    private static final int PENDING_NOTIF_MAX = 32;
    private static final int PENDING_CONTACT_MAX = 32;
    private static final int PENDING_ALBUM_MAX = 16;

    private static final class BitmapResult {
        final Bitmap bitmap;
        final boolean owned;

        BitmapResult(Bitmap bitmap, boolean owned) {
            this.bitmap = bitmap;
            this.owned = owned;
        }
    }

    private static final class ContactSource {
        final String notifKey;
        final String number;

        private ContactSource(String notifKey, String number) {
            this.notifKey = notifKey;
            this.number = number;
        }

        static ContactSource forNotif(String notifKey) {
            return new ContactSource(notifKey, null);
        }

        static ContactSource forNumber(String number) {
            return new ContactSource(null, number);
        }
    }

    private static final class AlbumArtSource {
        final String pkg;
        final String track;
        final String artist;

        AlbumArtSource(String pkg, String track, String artist) {
            this.pkg = pkg;
            this.track = track;
            this.artist = artist;
        }
    }

    private final Context context;
    private final Supplier<StatusBarNotification[]> activeNotifications;
    private final Supplier<MediaController> activeMediaController;

    private final Map<String, String> pendingNotifImages = boundedMap(PENDING_NOTIF_MAX);
    private final Map<String, ContactSource> pendingContactPhotos = boundedMap(PENDING_CONTACT_MAX);
    private final Map<String, AlbumArtSource> pendingAlbumArt = boundedMap(PENDING_ALBUM_MAX);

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

    private static <V> Map<String, V> boundedMap(int maxEntries) {
        return new LinkedHashMap<String, V>(16, 0.75f, true) {
            @Override
            protected boolean removeEldestEntry(Map.Entry<String, V> eldest) {
                return size() > maxEntries;
            }
        };
    }

    // MARK: - Cache lookups

    public File notifImageFile(String key) {
        return cacheFile(DIR_NOTIF_IMAGES, key, ".jpg");
    }

    public File contactPhotoFile(String hash) {
        return cacheFile(DIR_CONTACT_PHOTOS, hash, ".webp");
    }

    public File albumArtFile(String hash) {
        return cacheFile(DIR_ALBUM_ART, hash, ".jpg");
    }

    private File cacheFile(String dirName, String key, String ext) {
        return new File(new File(context.getCacheDir(), dirName), key + ext);
    }

    // MARK: - Lazy key/hash preparation (zero bitmap encode / disk I/O)

    /** Checks notification image presence and records its key for on-demand encoding. */
    public String prepareNotifImageKey(Bundle extras, String notifKey, long postTime) {
        if (extras == null || notifKey == null) return null;
        try {
            String key = null;
            Object pic = extras.get(Notification.EXTRA_PICTURE);
            if (pic instanceof Bitmap) {
                Bitmap b = (Bitmap) pic;
                key = sha1Short(notifKey + ":" + b.getWidth() + "x" + b.getHeight());
            } else {
                Object iconObj = extras.get(Notification.EXTRA_LARGE_ICON_BIG);
                if (iconObj instanceof Bitmap) {
                    Bitmap b = (Bitmap) iconObj;
                    key = sha1Short(notifKey + ":" + b.getWidth() + "x" + b.getHeight());
                } else if (iconObj instanceof Icon) {
                    key = sha1Short(notifKey + ":icon:" + postTime);
                }
            }
            if (key != null && !notifImageFile(key).exists()) {
                synchronized (pendingNotifImages) {
                    pendingNotifImages.put(key, notifKey);
                }
            }
            return key;
        } catch (Throwable t) {
            return null;
        }
    }

    /** Checks sender photo presence in a notification and records it for on-demand encoding. */
    public String prepareContactPhotoHash(Bundle extras, String notifKey, String senderName) {
        if (extras == null || senderName == null || senderName.isEmpty()) return null;
        String hash = sha1Short(senderName);
        if (contactPhotoFile(hash).exists()) return hash;
        if (!hasNotificationContactPhoto(extras)) return null;
        if (notifKey != null) {
            synchronized (pendingContactPhotos) {
                pendingContactPhotos.put(hash, ContactSource.forNotif(notifKey));
            }
        }
        return hash;
    }

    /** Checks if a caller has a contact photo URI and records it for on-demand encoding. */
    public String prepareContactPhotoByLookup(String name, String number) {
        if (!canReadContacts() || name == null || name.isEmpty() || number == null || number.isEmpty()) {
            return null;
        }
        String hash = sha1Short(name);
        if (contactPhotoFile(hash).exists()) return hash;
        try {
            if (queryContactPhotoUri(number) == null) return null;
            synchronized (pendingContactPhotos) {
                pendingContactPhotos.put(hash, ContactSource.forNumber(number));
            }
            return hash;
        } catch (Throwable ignored) {
            return null;
        }
    }

    /** Checks if album art exists for the current track and records it for on-demand encoding. */
    public String prepareAlbumArtHash(MediaMetadata meta, String pkg, String track, String artist) {
        if (pkg == null) return null;
        try {
            String hash = sha1Short(pkg + ":" + track + ":" + artist);
            if (albumArtFile(hash).exists()) return hash;
            if (!hasAlbumArtSource(meta, pkg)) return null;
            synchronized (pendingAlbumArt) {
                pendingAlbumArt.put(hash, new AlbumArtSource(pkg, track, artist));
            }
            return hash;
        } catch (Throwable t) {
            return null;
        }
    }

    // MARK: - On-demand materialization (called by AssetStore on Mac fetch)

    public void materializeNotifImage(String key) {
        File out = notifImageFile(key);
        if (out.exists()) return;
        String notifKey;
        synchronized (pendingNotifImages) {
            notifKey = pendingNotifImages.get(key);
        }
        StatusBarNotification sbn = findActiveNotification(notifKey);
        if (sbn == null || sbn.getNotification() == null || sbn.getNotification().extras == null) return;
        store(out, extractNotifImageBitmap(sbn.getNotification().extras), NOTIF_IMAGE_MAX_PX,
                Bitmap.CompressFormat.JPEG, NOTIF_IMAGE_KEEP);
    }

    public void materializeContactPhoto(String hash) {
        File out = contactPhotoFile(hash);
        if (out.exists()) return;
        ContactSource source;
        synchronized (pendingContactPhotos) {
            source = pendingContactPhotos.get(hash);
        }
        if (source == null) return;

        BitmapResult res = null;
        try {
            if (source.notifKey != null) {
                StatusBarNotification sbn = findActiveNotification(source.notifKey);
                if (sbn != null && sbn.getNotification() != null && sbn.getNotification().extras != null) {
                    res = extractContactPhotoBitmap(sbn.getNotification().extras);
                }
            } else if (source.number != null && canReadContacts()) {
                String photoUri = queryContactPhotoUri(source.number);
                if (photoUri != null) {
                    try (InputStream is = resolver().openInputStream(Uri.parse(photoUri))) {
                        if (is != null) {
                            Bitmap bmp = BitmapFactory.decodeStream(is);
                            if (bmp != null) res = new BitmapResult(bmp, true);
                        }
                    }
                }
            }
            store(out, res, CONTACT_PHOTO_MAX_PX, webpFormat(), CONTACT_PHOTO_KEEP);
        } catch (Throwable t) {
            // Contact reads reach a content provider: any failure leaves the hash
            // pending, so the next Mac fetch retries it.
            if (res != null && res.owned) res.bitmap.recycle();
        }
    }

    public void materializeAlbumArt(String hash) {
        File out = albumArtFile(hash);
        if (out.exists()) return;
        AlbumArtSource source;
        synchronized (pendingAlbumArt) {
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

    /** Writes one freshly decoded bitmap to its cache file; recycles only what it owns. */
    private static void store(File out, BitmapResult res, int maxDim,
                              Bitmap.CompressFormat format, int keepCount) {
        if (res == null || res.bitmap == null) return;
        try {
            writeScaledImage(out, res.bitmap, res.owned, maxDim, format, IMAGE_QUALITY, keepCount);
        } catch (Throwable t) {
            if (res.owned) res.bitmap.recycle();
        }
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

    private String queryContactPhotoUri(String number) {
        Uri uri = Uri.withAppendedPath(ContactsContract.PhoneLookup.CONTENT_FILTER_URI,
                Uri.encode(number));
        try (Cursor c = resolver().query(uri,
                new String[]{ContactsContract.PhoneLookup.PHOTO_URI}, null, null, null)) {
            if (c != null && c.moveToFirst()) {
                return c.getString(0);
            }
        } catch (Throwable ignored) {
        }
        return null;
    }

    private boolean canReadContacts() {
        return context.checkSelfPermission("android.permission.READ_CONTACTS")
                == PackageManager.PERMISSION_GRANTED;
    }

    private ContentResolver resolver() {
        return context.getContentResolver();
    }

    // MARK: - Bitmap & presence inspection helpers

    private StatusBarNotification findActiveNotification(String notifKey) {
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

    private BitmapResult extractNotifImageBitmap(Bundle extras) {
        Object pic = extras.get(Notification.EXTRA_PICTURE);
        if (pic instanceof Bitmap) return new BitmapResult((Bitmap) pic, false);
        Object iconObj = extras.get(Notification.EXTRA_LARGE_ICON_BIG);
        if (iconObj instanceof Icon) return iconToBitmapResult(context, (Icon) iconObj);
        if (iconObj instanceof Bitmap) return new BitmapResult((Bitmap) iconObj, false);
        return null;
    }

    private boolean hasNotificationContactPhoto(Bundle extras) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            Person sender = lastSenderPerson(extras);
            if (sender != null && sender.getIcon() != null) {
                return true;
            }
        }
        Object large = extras.get(Notification.EXTRA_LARGE_ICON);
        return large instanceof Bitmap || large instanceof Icon;
    }

    private BitmapResult extractContactPhotoBitmap(Bundle extras) {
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

    private static Person lastSenderPerson(Bundle extras) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) return null;
        Parcelable[] messages = extras.getParcelableArray(Notification.EXTRA_MESSAGES);
        if (messages == null || messages.length == 0) return null;
        Object last = messages[messages.length - 1];
        if (!(last instanceof Bundle)) return null;
        Object person = ((Bundle) last).getParcelable("sender_person");
        return person instanceof Person ? (Person) person : null;
    }

    private boolean hasAlbumArtSource(MediaMetadata meta, String pkg) {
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

    private boolean hasTransportNotificationArtwork(String pkg) {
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

    /** Presence check only: no decode, so it is cheap on the capture path. */
    private static boolean extrasHasArtwork(Bundle extras) {
        if (extras.get(Notification.EXTRA_PICTURE) instanceof Bitmap) return true;
        Object icon = extras.get(Notification.EXTRA_LARGE_ICON_BIG);
        if (icon == null) icon = extras.get(Notification.EXTRA_LARGE_ICON);
        return icon instanceof Icon || icon instanceof Bitmap;
    }

    private BitmapResult albumArtBitmap(MediaMetadata meta, String pkg) {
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

    /** Fallback for apps that only surface artwork on their media notification. */
    private BitmapResult transportNotificationBitmap(String pkg) {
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

    private BitmapResult largeIconBitmap(Bundle extras) {
        Object icon = extras.get(Notification.EXTRA_LARGE_ICON_BIG);
        if (icon == null) icon = extras.get(Notification.EXTRA_LARGE_ICON);
        if (icon instanceof Icon) return iconToBitmapResult(context, (Icon) icon);
        if (icon instanceof Bitmap) return new BitmapResult((Bitmap) icon, false);
        return null;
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

    // MARK: - Shared encode / prune helpers

    private static Bitmap.CompressFormat webpFormat() {
        return Build.VERSION.SDK_INT >= Build.VERSION_CODES.R
                ? Bitmap.CompressFormat.WEBP_LOSSY
                : Bitmap.CompressFormat.WEBP;
    }

    private static void writeScaledImage(File out, Bitmap src, boolean ownsSrc, int maxDim,
                                         Bitmap.CompressFormat format, int quality, int keepCount)
            throws Exception {
        File dir = out.getParentFile();
        if (dir != null && !dir.exists()) dir.mkdirs();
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

    private static BitmapResult iconToBitmapResult(Context context, Icon icon) {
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
