package in.sj010.adbble.notify;

import in.sj010.adbble.R;
import in.sj010.adbble.adb.AdbWifi;
import in.sj010.adbble.provider.ClipFileProvider;
import in.sj010.adbble.receiver.MacShareCopyReceiver;
import in.sj010.adbble.receiver.SaveImageReceiver;
import in.sj010.adbble.service.AdbBleService;

import android.app.Notification;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.Uri;
import android.os.Build;
import android.util.Log;

import java.io.File;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.concurrent.Executor;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.function.Consumer;

/**
 * Mac -> phone handover banners: staged clip text, links with Open Graph preview,
 * stream offers, received shares, the Mac Drive card, and install results.
 * Every banner is a {@link Banner} value; {@link #post} is the only builder.
 */
public final class HandoverNotifications extends HandoverNotificationsPosting {
    /** Content URI via {@link ClipFileProvider} so any viewer/installer can open the file. */
    Intent openFileIntent(String path) {
        String relative = path.startsWith("/") ? path.substring(1) : path;
        Uri.Builder ub = new Uri.Builder()
                .scheme("content")
                .authority(ClipFileProvider.AUTHORITY)
                .appendPath("shared");
        for (String seg : relative.split("/")) {
            if (!seg.isEmpty()) ub.appendPath(seg);
        }
        return new Intent(Intent.ACTION_VIEW)
                .setDataAndType(ub.build(), ClipFileProvider.mimeTypeForName(relative, "*/*"))
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_GRANT_READ_URI_PERMISSION);
    }
    /**
     * One banner per finished Mac -> phone share (ADR-008). A batch is a single
     * PUT per file, so the service waits for the quiet gap and passes the count.
     * Tapping opens the folder the files landed in.
     */
    public void postReceived(int count, String path, String macName) {
        if (path == null || count < 1) return;
        int slash = path.lastIndexOf('/');
        String folder = slash > 0 ? path.substring(0, slash) : "/";
        String name = slash >= 0 ? path.substring(slash + 1) : path;
        String where = folder.substring(folder.lastIndexOf('/') + 1);
        String text = where.isEmpty() ? "Saved to Download" : "Saved to " + where;

        Intent open = count == 1 ? openFileIntent(path) : openFolderIntent(folder);
        PendingIntent pi = activityPending(count == 1 ? 1 : 0, open);
        post(new Banner(count > 1 ? count + " files received" : name, text, text)
                .sub(macName).open(pi).action("Open", pi), RECEIVED_ID, "received");
    }
    PendingIntent broadcastPending(int requestCode, Class<?> receiver, String action,
                                           Consumer<Intent> fill) {
        Intent intent = new Intent(context, receiver).setAction(action);
        fill.accept(intent);
        return PendingIntent.getBroadcast(context, requestCode, intent, PI_FLAGS);
    }
    PendingIntent copyPendingIntent(String value, String label, int requestCode) {
        return broadcastPending(requestCode, MacShareCopyReceiver.class,
                MacShareCopyReceiver.ACTION_COPY, intent -> {
                    intent.putExtra(MacShareCopyReceiver.EXTRA_VALUE, value);
                    intent.putExtra(MacShareCopyReceiver.EXTRA_LABEL, label);
                });
    }
    /**
     * Mac Drive ready card for third-party file managers. Password stays out
     * of the visible text; Copy Host / Copy Pass actions stage each value.
     * Host copies the bare IP: standard file-manager forms (Material Files,
     * Solid, MiXplorer) take hostname and port in separate fields and
     * reject a full URL in Hostname.
     */
    public void postMacShare(String ip, int port, String user, String pass) {
        if (ip == null || ip.trim().isEmpty()) return;
        String hostUrl = "http://" + ip + ":" + port + "/";
        String detail = hostUrl + "\nHost: " + ip + "\nPort: " + port
                + "\nUsername: " + user + "\nUse Copy Pass for the password.";
        Banner banner = new Banner("Mac Drive ready", hostUrl, detail)
                .sticky()
                .action("Copy Host", copyPendingIntent(ip, "Host copied", 201));
        if (pass != null && !pass.isEmpty()) {
            banner.action("Copy Pass", copyPendingIntent(pass, "Password copied", 202));
        }
        post(banner, MAC_SHARE_ID, "mac-share");
    }
    /** Banner-sized bitmap from a staged clip image. */
    static Bitmap decodeFile(File file) {
        try {
            BitmapFactory.Options bounds = new BitmapFactory.Options();
            bounds.inJustDecodeBounds = true;
            BitmapFactory.decodeFile(file.getAbsolutePath(), bounds);
            int sample = sampleFor(bounds);
            if (sample == 0) return null;
            BitmapFactory.Options opts = new BitmapFactory.Options();
            opts.inSampleSize = sample;
            opts.inPreferredConfig = Bitmap.Config.RGB_565;
            return BitmapFactory.decodeFile(file.getAbsolutePath(), opts);
        } catch (RuntimeException e) {
            Log.w(TAG, "Could not decode image for notification", e);
            return null;
        }
    }
    public void postImage(File imageFile, String mimeType, String macName) {
        if (imageFile == null || !imageFile.exists()) return;
        ensurePermission();
        String title = macName != null ? macName : "Image from Mac";
        String text = "Tap to open \u00b7 Copied to clipboard";
        Uri contentUri = Uri.parse("content://" + ClipFileProvider.AUTHORITY + "/" + imageFile.getName());
        Intent view = new Intent(Intent.ACTION_VIEW)
                .setDataAndType(contentUri, mimeType)
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);

        Intent save = new Intent(Intent.ACTION_SEND);
        save.setType(mimeType);
        save.putExtra(Intent.EXTRA_STREAM, contentUri);
        save.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);

        post(new Banner(title, text, text)
                        .picture(decodeFile(imageFile))
                        .open(activityPending(101, view))
                        .action("Save to Downloads", broadcastPending(102, SaveImageReceiver.class,
                                SaveImageReceiver.ACTION_SAVE_DOWNLOAD, intent -> {
                                    intent.putExtra(SaveImageReceiver.EXTRA_FILE_PATH, imageFile.getAbsolutePath());
                                    intent.putExtra(SaveImageReceiver.EXTRA_MIME_TYPE, mimeType);
                                }))
                        .action("Share", activityPending(103, Intent.createChooser(save, "Share image"))),
                HANDOVER_ID, "image");
    }
    public HandoverNotifications(Context context, NotificationManager manager, String channelId, Executor io, AdbWifi adbWifi) {
        this.context = context;
        this.manager = manager;
        this.channelId = channelId;
        this.io = io;
        this.adbWifi = adbWifi;
        this.installed = new InstalledNotifier(this);
    }
}
