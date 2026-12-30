package in.sj010.adbble.transfer;

import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.media.MediaMetadata;
import android.media.session.MediaController;
import android.net.Uri;
import android.os.Bundle;
import android.service.notification.StatusBarNotification;

import java.io.File;
import java.io.InputStream;
import java.util.function.Supplier;

/**
 * Resolves and caches binary artwork that rides alongside forwarded notifications:
 * BigPicture images, sender photos, and album art. Keys/hashes are computed lazily
 * when notifications/media change; bitmaps are scaled, compressed, and written to
 * disk only when the Mac actually fetches the asset over HTTP or L2CAP.
 */
public final class NotifAssets {
    private final NotifAssetsCache cache;
    private final NotifAssetsContactPhoto contactPhoto;
    private final NotifAssetsImageStore imageStore;
    private final NotifAssetsContactMaterializer materializer;

    public NotifAssets(Context context, Supplier<StatusBarNotification[]> activeNotifications) {
        this(context, activeNotifications, null);
    }

    public NotifAssets(Context context,
                       Supplier<StatusBarNotification[]> activeNotifications,
                       Supplier<MediaController> activeMediaController) {
        this.cache = new NotifAssetsCache(context, activeNotifications, activeMediaController);
        this.contactPhoto = new NotifAssetsContactPhoto(this.cache);
        this.imageStore = new NotifAssetsImageStore(this.cache);
        this.materializer = new NotifAssetsContactMaterializer(this.cache, this.imageStore);
    }

    public File notifImageFile(String key) { return cache.notifImageFile(key); }
    public File contactPhotoFile(String hash) { return cache.contactPhotoFile(hash); }
    public File albumArtFile(String hash) { return cache.albumArtFile(hash); }
    public static String sha1Short(String input) { return NotifAssetsCache.sha1Short(input); }
    public String prepareNotifImageKey(Bundle extras, String notifKey, long postTime) {
        return cache.prepareNotifImageKey(extras, notifKey, postTime);
    }
    public String prepareContactPhotoHash(Bundle extras, String notifKey, String senderName) {
        return cache.prepareContactPhotoHash(extras, notifKey, senderName);
    }
    public String prepareContactPhotoByLookup(String name, String number) {
        return contactPhoto.prepareContactPhotoByLookup(name, number);
    }
    public String prepareAlbumArtHash(MediaMetadata meta, String pkg, String track, String artist) {
        return contactPhoto.prepareAlbumArtHash(meta, pkg, track, artist);
    }
    public static Bitmap scaleBitmapMax(Bitmap src, int maxDim) {
        return NotifAssetsContactPhoto.scaleBitmapMax(src, maxDim);
    }
    public static void pruneDir(File dir, int maxFiles) {
        NotifAssetsImageStore.pruneDir(dir, maxFiles);
    }
    public void materializeNotifImage(String key) {
        imageStore.materializeNotifImage(key);
    }
    public void materializeContactPhoto(String hash) {
        materializer.materializeContactPhoto(hash);
    }

    /** Decodes a URI bitmap subsampled to roughly `targetDim`, avoiding multi-MB decodes. */
    Bitmap decodeSampledUriBitmap(Uri uri, int targetDim) {
        try {
            BitmapFactory.Options bounds = new BitmapFactory.Options();
            bounds.inJustDecodeBounds = true;
            try (InputStream is = cache.resolver().openInputStream(uri)) {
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
            try (InputStream is = cache.resolver().openInputStream(uri)) {
                return is != null ? BitmapFactory.decodeStream(is, null, opts) : null;
            }
        } catch (Throwable ignored) {
            return null;
        }
    }
    NotifAssetsImageStore.BitmapResult albumArtBitmap(MediaMetadata meta, String pkg) {
        if (meta != null) {
            try {
                Bitmap bmp = meta.getBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART);
                if (bmp == null) bmp = meta.getBitmap(MediaMetadata.METADATA_KEY_ART);
                if (bmp != null) return new NotifAssetsImageStore.BitmapResult(bmp, false);
            } catch (Throwable ignored) {
            }
            String uriStr = meta.getString(MediaMetadata.METADATA_KEY_ALBUM_ART_URI);
            if (uriStr == null || uriStr.isEmpty()) {
                uriStr = meta.getString(MediaMetadata.METADATA_KEY_ART_URI);
            }
            if (uriStr != null && !uriStr.isEmpty()) {
                Bitmap bmp = decodeSampledUriBitmap(Uri.parse(uriStr), NotifAssetsCache.ALBUM_ART_MAX_PX);
                if (bmp != null) return new NotifAssetsImageStore.BitmapResult(bmp, true);
            }
        }
        return materializer.transportNotificationBitmap(pkg);
    }
    public void materializeAlbumArt(String hash) {
        File out = cache.albumArtFile(hash);
        if (out.exists()) return;
        NotifAssetsCache.AlbumArtSource source;
        synchronized (cache.albumArtLock()) {
            source = cache.pendingAlbumArt.get(hash);
        }
        if (source == null) return;

        MediaMetadata meta = null;
        MediaController mc = cache.activeMediaController != null ? cache.activeMediaController.get() : null;
        if (mc != null && source.pkg.equals(mc.getPackageName())) {
            meta = mc.getMetadata();
        }
        NotifAssetsImageStore.store(out, albumArtBitmap(meta, source.pkg), NotifAssetsCache.ALBUM_ART_MAX_PX,
                Bitmap.CompressFormat.JPEG, NotifAssetsCache.ALBUM_ART_KEEP);
    }
    public String lastOutgoingNumber() {
        return contactPhoto.lastOutgoingNumber();
    }
    public String contactName(String number) {
        return contactPhoto.contactName(number);
    }
}
