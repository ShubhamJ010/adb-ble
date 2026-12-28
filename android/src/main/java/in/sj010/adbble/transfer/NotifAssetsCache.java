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
abstract class NotifAssetsCache {
    static final char[] HEX = "0123456789abcdef".toCharArray();
    static final String DIR_NOTIF_IMAGES = "notif_images";
    static final String DIR_CONTACT_PHOTOS = "contact_photos";
    static final String DIR_ALBUM_ART = "album_art";
    static final int NOTIF_IMAGE_MAX_PX = 480;
    static final int CONTACT_PHOTO_MAX_PX = 128;
    static final int ALBUM_ART_MAX_PX = 160;
    static final int NOTIF_IMAGE_KEEP = 20;
    static final int CONTACT_PHOTO_KEEP = 50;
    static final int ALBUM_ART_KEEP = 30;
    static final int IMAGE_QUALITY = 80;
    static final int PENDING_NOTIF_MAX = 32;
    static final int PENDING_CONTACT_MAX = 32;
    static final int PENDING_ALBUM_MAX = 16;
    Context context;
    Supplier<StatusBarNotification[]> activeNotifications;
    Supplier<MediaController> activeMediaController;
    final Map<String, String> pendingNotifImages = boundedMap(PENDING_NOTIF_MAX);
    final Map<String, ContactSource> pendingContactPhotos = boundedMap(PENDING_CONTACT_MAX);
    final Map<String, AlbumArtSource> pendingAlbumArt = boundedMap(PENDING_ALBUM_MAX);
    private final Object notifImagesLock = new Object();
    private final Object contactPhotosLock = new Object();
    private final Object albumArtLock = new Object();
    Object notifImagesLock() { return notifImagesLock; }
    Object contactPhotosLock() { return contactPhotosLock; }
    Object albumArtLock() { return albumArtLock; }
    static <V> Map<String, V> boundedMap(int maxEntries) {
        return new LinkedHashMap<String, V>(16, 0.75f, true) {
            @Override
            protected boolean removeEldestEntry(Map.Entry<String, V> eldest) {
                return size() > maxEntries;
            }
        };
    }
    File cacheFile(String dirName, String key, String ext) {
        return new File(new File(context.getCacheDir(), dirName), key + ext);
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
                synchronized (notifImagesLock()) {
                    pendingNotifImages.put(key, notifKey);
                }
            }
            return key;
        } catch (Throwable t) {
            return null;
        }
    }
    static Person lastSenderPerson(Bundle extras) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) return null;
        Parcelable[] messages = extras.getParcelableArray(Notification.EXTRA_MESSAGES);
        if (messages == null || messages.length == 0) return null;
        Object last = messages[messages.length - 1];
        if (!(last instanceof Bundle)) return null;
        Object person = ((Bundle) last).getParcelable("sender_person");
        return person instanceof Person ? (Person) person : null;
    }
    boolean hasNotificationContactPhoto(Bundle extras) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            Person sender = lastSenderPerson(extras);
            if (sender != null && sender.getIcon() != null) {
                return true;
            }
        }
        Object large = extras.get(Notification.EXTRA_LARGE_ICON);
        return large instanceof Bitmap || large instanceof Icon;
    }
    static final class ContactSource {
        final String notifKey;
        final String number;

        ContactSource(String notifKey, String number) {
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
    /** Checks sender photo presence in a notification and records it for on-demand encoding. */
    public String prepareContactPhotoHash(Bundle extras, String notifKey, String senderName) {
        if (extras == null || senderName == null || senderName.isEmpty()) return null;
        String hash = sha1Short(senderName);
        if (contactPhotoFile(hash).exists()) return hash;
        if (!hasNotificationContactPhoto(extras)) return null;
        if (notifKey != null) {
            synchronized (contactPhotosLock()) {
                pendingContactPhotos.put(hash, ContactSource.forNotif(notifKey));
            }
        }
        return hash;
    }
    ContentResolver resolver() {
        return context.getContentResolver();
    }
    String queryContactPhotoUri(String number) {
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
    boolean canReadContacts() {
        return context.checkSelfPermission("android.permission.READ_CONTACTS")
                == PackageManager.PERMISSION_GRANTED;
    }
    static final class AlbumArtSource {
        final String pkg;
        final String track;
        final String artist;

        AlbumArtSource(String pkg, String track, String artist) {
            this.pkg = pkg;
            this.track = track;
            this.artist = artist;
        }
    }
}
