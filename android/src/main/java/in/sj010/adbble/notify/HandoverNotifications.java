package in.sj010.adbble.notify;

import in.sj010.adbble.R;
import in.sj010.adbble.provider.ClipFileProvider;
import in.sj010.adbble.receiver.MacShareCopyReceiver;
import in.sj010.adbble.receiver.SaveImageReceiver;
import in.sj010.adbble.service.AdbPortService;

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

import java.util.List;
import java.util.concurrent.Executor;
import java.util.concurrent.atomic.AtomicInteger;

import rikka.shizuku.Shizuku;
import moe.shizuku.server.IRemoteProcess;
import moe.shizuku.server.IShizukuService;

public final class HandoverNotifications {
    private static final int HANDOVER_ID = 2001;
    private static final int LINK_ID = 2002;
    private static final int RECEIVED_ID = 2003;
    private static final int STREAM_ID = 2004;
    private static final int MAC_SHARE_ID = 2006;
    private static final int INSTALLED_ID = 2007;

    private static final String TAG = "HandoverNotifications";

    private final Context context;
    private final NotificationManager manager;
    private final String channelId;
    private final Executor io;
    private boolean grantAttempted;
    /** Bumped on each clip and on cancel, so a late preview cannot replace a newer notification. */
    private final AtomicInteger linkEpoch = new AtomicInteger();
    /** Bumped on each stream offer and cancel, so a late preview cannot replace a newer banner. */
    private final AtomicInteger streamEpoch = new AtomicInteger();

    public HandoverNotifications(Context context, NotificationManager manager, String channelId, Executor io) {
        this.context = context;
        this.manager = manager;
        this.channelId = channelId;
        this.io = io;
    }

    public void cancel() {
        linkEpoch.incrementAndGet();
        streamEpoch.incrementAndGet();
        if (manager == null) return;
        manager.cancel(HANDOVER_ID);
        manager.cancel(LINK_ID);
        manager.cancel(STREAM_ID);
    }

    /**
     * Stream offer for a Mac-local video (LAN HTTP Range, mime=video/*) or a
     * browser page (mime=text/html: opens natively, gets a silent thumbnail
     * upgrade once the link preview lands).
     */
    public void postStream(String url, String title, String mime, long posSec, String macName) {
        if (manager == null || url == null || url.isEmpty()) return;
        if (!hasPermission() && !grantAttempted) {
            grantAttempted = true;
            grantPermissionViaShizuku();
        }
        boolean web = "text/html".equals(mime);
        int epoch = streamEpoch.incrementAndGet();
        postBuilt(buildStream(url, title, web, mime, posSec, macName, null, false), STREAM_ID, "stream");
        if (!web || !LinkPreview.isFetchablePublicUrl(url) || !hasInternet()) return;
        try {
            io.execute(() -> {
                LinkPreview preview = LinkPreview.fetch(url);
                if (epoch != streamEpoch.get() || preview == null || !preview.useful()) return;
                postBuilt(buildStream(url, title, web, mime, posSec, macName, preview, true),
                        STREAM_ID, "stream-preview");
            });
        } catch (Throwable t) {
            Log.w(TAG, "Stream preview fetch not started", t);
        }
    }

    private Notification buildStream(String url, String title, boolean web, String mime,
                                     long posSec, String macName, LinkPreview preview, boolean silentUpgrade) {
        String name = (title == null || title.isEmpty()) ? (web ? "Link from Mac" : "Video from Mac") : title;
        String content;
        if (web) {
            content = posSec > 0
                    ? "Tap to open \u00b7 resume " + (posSec / 60) + ":" + String.format("%02d", posSec % 60)
                    : "Tap to open";
        } else {
            content = posSec > 0
                    ? "Tap to stream \u00b7 resume " + (posSec / 60) + ":" + String.format("%02d", posSec % 60)
                    : "Tap to stream from Mac";
        }
        Notification.Builder builder = baseBuilder();
        if (silentUpgrade) builder.setOnlyAlertOnce(true);
        builder.setContentTitle(name).setContentText(content);
        if (preview != null) {
            Bitmap picture = decodePreview(preview.image);
            if (picture != null) {
                builder.setStyle(new Notification.BigPictureStyle().bigPicture(picture)
                        .setBigContentTitle(name).setSummaryText(content));
                builder.setLargeIcon(picture);
                String site = limit(preview.siteName, 88);
                if (site != null) builder.setSubText(site);
            } else {
                builder.setStyle(new Notification.BigTextStyle().bigText(content));
            }
        } else {
            builder.setStyle(new Notification.BigTextStyle().bigText(content));
        }
        if (macName != null && preview == null) builder.setSubText(macName);

        // Route every tap through the service so the Mac learns the offer was
        // opened (0x0F) before the player launches — local files included,
        // else Mac resume can cancel the server under a starting player.
        Intent viaService = new Intent(AdbPortService.ACTION_STREAM_OPEN);
        viaService.setClass(context, AdbPortService.class);
        viaService.putExtra(AdbPortService.EXTRA_STREAM_URL, url);
        viaService.putExtra(AdbPortService.EXTRA_STREAM_MIME,
                mime == null || mime.isEmpty() ? (web ? "text/html" : "video/*") : mime);
        viaService.putExtra(AdbPortService.EXTRA_STREAM_POS, posSec);
        viaService.putExtra(AdbPortService.EXTRA_STREAM_TITLE, name);
        PendingIntent pi = PendingIntent.getService(
                context, STREAM_ID, viaService,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        builder.setContentIntent(pi);
        builder.addAction(new Notification.Action.Builder(null, web ? "Open" : "Play", pi).build());
        if (web) {
            Intent copy = new Intent(AdbPortService.ACTION_COPY_LINK);
            copy.setClass(context, AdbPortService.class);
            copy.putExtra(AdbPortService.EXTRA_COPY_LINK, url);
            PendingIntent copyPi = PendingIntent.getService(
                    context, STREAM_ID + 1, copy,
                    PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
            builder.addAction(new Notification.Action.Builder(null, "Copy", copyPi).build());
        }
        return builder.build();
    }

    public void cancelStream() {
        streamEpoch.incrementAndGet();
        if (manager != null) manager.cancel(STREAM_ID);
    }

    public static boolean isLink(String text) {
        return text.startsWith("http://") || text.startsWith("https://");
    }

    /** Collapsed-text preview; the BigText style still carries the full clip. */
    private static String clipped(String text) {
        return text.length() > 300 ? text.substring(0, 300) + "…" : text;
    }

    private boolean hasPermission() {
        return Build.VERSION.SDK_INT < 33
                || context.checkSelfPermission("android.permission.POST_NOTIFICATIONS") == PackageManager.PERMISSION_GRANTED;
    }

    /**
     * Shell has no POST_NOTIFICATIONS grant of its own; run `pm grant` through
     * Shizuku so handover notifications can surface on Android 13+. Uses the
     * bounded IO pool because `waitFor` on a remote process can block forever,
     * and this must never stall the single handover thread.
     */
    private void grantPermissionViaShizuku() {
        io.execute(() -> {
            if (!Shizuku.pingBinder()) {
                Log.w(TAG, "Shizuku not running, cannot grant POST_NOTIFICATIONS");
                return;
            }
            try {
                IShizukuService service = IShizukuService.Stub.asInterface(Shizuku.getBinder());
                if (service == null) return;
                IRemoteProcess process = service.newProcess(
                        new String[]{"sh", "-c", "pm grant " + context.getPackageName() + " android.permission.POST_NOTIFICATIONS"},
                        null, null
                );
                process.waitFor();
                Log.i(TAG, "Granted POST_NOTIFICATIONS via Shizuku");
            } catch (Throwable t) {
                Log.w(TAG, "Failed to grant POST_NOTIFICATIONS via Shizuku", t);
            }
        });
    }

    /**
     * Posts the Mac -> phone handover notification. Links open in the browser.
     * The clip is already staged in the clipboard and history by the receive
     * listener, so this only surfaces the banner.
     *
     * <p>A link is posted with the plain host banner immediately. When the phone
     * has a network, the same id is replaced with the Open Graph title,
     * description, and image. No network, a private host, or a failed fetch
     * leaves the plain banner in place.
     */
    public void postText(String body, String macName) {
        if (body == null || body.trim().isEmpty()) return;
        String text = body.trim();
        boolean link = isLink(text);
        int epoch = linkEpoch.incrementAndGet();

        if (!hasPermission() && !grantAttempted) {
            grantAttempted = true;
            grantPermissionViaShizuku();
        }

        if (!link) {
            if (manager != null) manager.cancel(LINK_ID);
            postBuilt(buildText(text, macName), HANDOVER_ID, "text");
            return;
        }

        if (manager != null) manager.cancel(HANDOVER_ID);
        postBuilt(buildLink(text, macName, null), LINK_ID, "link");
        if (!LinkPreview.isFetchablePublicUrl(text) || !hasInternet()) return;
        try {
            io.execute(() -> {
                LinkPreview preview = LinkPreview.fetch(text);
                if (epoch != linkEpoch.get()) return;
                if (preview == null || !preview.useful()) {
                    Log.i(TAG, "Link preview unavailable, kept plain notification");
                    return;
                }
                postBuilt(buildLink(text, macName, preview), LINK_ID, "link-preview");
            });
        } catch (Throwable t) {
            Log.w(TAG, "Link preview fetch not started", t);
        }
    }

    private Notification.Builder baseBuilder() {
        Notification.Builder builder;
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            builder = new Notification.Builder(context, channelId);
        } else {
            builder = new Notification.Builder(context);
        }
        return builder.setSmallIcon(R.drawable.ic_ble_only)
                .setAutoCancel(true)
                .setShowWhen(true);
    }

    private Notification buildText(String text, String macName) {
        Notification.Builder builder = baseBuilder();
        String title = macName != null ? macName : "From Mac";
        builder.setContentTitle(title)
                .setContentText(clipped(text))
                .setStyle(new Notification.BigTextStyle().bigText(text));
        Intent share = new Intent(Intent.ACTION_SEND);
        share.setType("text/plain");
        share.putExtra(Intent.EXTRA_TEXT, text);
        Intent chooser = Intent.createChooser(share, "Share clip");
        chooser.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        builder.setContentIntent(PendingIntent.getActivity(
                context, 0, chooser,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE));
        return builder.build();
    }

    /**
     * {@code preview == null} is the plain banner: host as the title, "Tap to open",
     * and the URL in the expanded text.
     */
    private Notification buildLink(String text, String macName, LinkPreview preview) {
        Notification.Builder builder = baseBuilder();
        String host = displayHost(text);
        String title = host != null ? host : (macName != null ? macName : "From Mac");
        String content = "Tap to open";
        String big = text;
        Bitmap picture = null;

        if (preview != null) {
            String pageTitle = limit(preview.title, 88);
            String siteName = limit(preview.siteName, 88);
            String description = limit(preview.description, 120);
            String expanded = limit(preview.description, 300);
            String siteOrHost = siteName != null ? siteName : host;
            if (pageTitle != null) {
                title = pageTitle;
            } else if (siteName != null) {
                title = siteName;
            }
            if (description != null) {
                content = description;
                if (pageTitle != null && siteOrHost != null) builder.setSubText(siteOrHost);
            } else if (pageTitle != null && siteOrHost != null) {
                content = siteOrHost;
            }
            if (expanded != null) big = expanded;
            picture = decodePreview(preview.image);
        }

        builder.setContentTitle(title).setContentText(content);
        if (picture != null) {
            Notification.BigPictureStyle style = new Notification.BigPictureStyle()
                    .bigPicture(picture)
                    .setBigContentTitle(title)
                    .setSummaryText(content);
            builder.setStyle(style).setLargeIcon(picture);
        } else {
            builder.setStyle(new Notification.BigTextStyle().bigText(big));
        }

        Intent open = new Intent(Intent.ACTION_VIEW, Uri.parse(text));
        open.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        PendingIntent pi = PendingIntent.getActivity(
                context, 0, open,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        builder.setContentIntent(pi);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.KITKAT_WATCH) {
            builder.addAction(new Notification.Action.Builder(
                    R.drawable.ic_ble_only, "Open", pi).build());
        }
        return builder.build();
    }

    /**
     * One banner per finished Mac -> phone share (ADR-008). A batch is a single
     * PUT per file, so the service waits for the quiet gap and passes the count.
     * Tapping opens the folder the files landed in.
     */
    public void postReceived(int count, String path, String macName) {
        if (manager == null || path == null || count < 1) return;
        int slash = path.lastIndexOf('/');
        String folder = slash > 0 ? path.substring(0, slash) : "/";
        String name = slash >= 0 ? path.substring(slash + 1) : path;
        String title = count > 1 ? count + " files received" : name;
        String where = folder.substring(folder.lastIndexOf('/') + 1);
        String text = where.isEmpty() ? "Saved to Download" : "Saved to " + where;

        Notification.Builder builder = baseBuilder();
        builder.setContentTitle(title).setContentText(text)
                .setStyle(new Notification.BigTextStyle().bigText(text));
        if (macName != null) builder.setSubText(macName);

        Intent open = count == 1 ? openFileIntent(path) : openFolderIntent(folder);
        PendingIntent pi = PendingIntent.getActivity(
                context, count == 1 ? 1 : 0, open,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        builder.setContentIntent(pi);
        builder.addAction(new Notification.Action.Builder(null, "Open", pi).build());
        postBuilt(builder.build(), RECEIVED_ID, "received");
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
        Notification.Builder builder = baseBuilder();
        builder.setContentTitle("Mac Drive ready")
                .setContentText(hostUrl)
                .setStyle(new Notification.BigTextStyle().bigText(
                        hostUrl + "\nHost: " + ip + "\nPort: " + port
                                + "\nUsername: " + user + "\nUse Copy Pass for the password."));
        builder.setAutoCancel(false);
        builder.addAction(new Notification.Action.Builder(null, "Copy Host",
                copyPendingIntent(ip, "Host copied", 201)).build());
        if (pass != null && !pass.isEmpty()) {
            builder.addAction(new Notification.Action.Builder(null, "Copy Pass",
                    copyPendingIntent(pass, "Password copied", 202)).build());
        }
        postBuilt(builder.build(), MAC_SHARE_ID, "mac-share");
    }

    /**
     * One banner when an ADB-originated install finishes on the phone (the
     * Mac installs silently from the desk; Android itself confirms). Tapping
     * opens the newly installed app when it has a launcher entry.
     */
    public void postInstalled(String label, boolean replacing, String pkg, String macName) {
        if (manager == null || label == null || label.isEmpty()) return;
        String text = replacing ? "Updated" : "Installed";
        Notification.Builder builder = baseBuilder();
        builder.setContentTitle(label).setContentText(text)
                .setStyle(new Notification.BigTextStyle().bigText(text));
        if (macName != null) builder.setSubText(macName);
        try {
            Intent launch = context.getPackageManager().getLaunchIntentForPackage(pkg);
            if (launch != null) {
                launch.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                builder.setContentIntent(PendingIntent.getActivity(
                        context, 7, launch,
                        PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE));
            }
        } catch (Throwable ignored) {
            // No launcher entry: the banner still confirms the install.
        }
        postBuilt(builder.build(), INSTALLED_ID, "installed");
    }

    private PendingIntent copyPendingIntent(String value, String label, int requestCode) {
        Intent copy = new Intent(context, MacShareCopyReceiver.class);
        copy.setAction(MacShareCopyReceiver.ACTION_COPY);
        copy.putExtra(MacShareCopyReceiver.EXTRA_VALUE, value);
        copy.putExtra(MacShareCopyReceiver.EXTRA_LABEL, label);
        return PendingIntent.getBroadcast(context, requestCode, copy,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
    }

    /** Content URI via {@link ClipFileProvider} so any viewer/installer can open the file. */
    private Intent openFileIntent(String path) {
        String relative = path.startsWith("/") ? path.substring(1) : path;
        Uri.Builder ub = new Uri.Builder()
                .scheme("content")
                .authority(ClipFileProvider.AUTHORITY)
                .appendPath("shared");
        for (String seg : relative.split("/")) {
            if (!seg.isEmpty()) ub.appendPath(seg);
        }
        String mime = ClipFileProvider.mimeTypeForName(relative, "*/*");
        return new Intent(Intent.ACTION_VIEW)
                .setDataAndType(ub.build(), mime)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_GRANT_READ_URI_PERMISSION);
    }

    /** DocumentsUI document URI for a folder under `/sdcard`; no FileProvider needed. */
    private Intent openFolderIntent(String folder) {
        String relative = folder.startsWith("/") ? folder.substring(1) : folder;
        Uri uri = Uri.parse("content://com.android.externalstorage.documents/document/primary%3A"
                + Uri.encode(relative));
        Intent open = new Intent(Intent.ACTION_VIEW)
                .setDataAndType(uri, "vnd.android.document/directory");
        open.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_GRANT_READ_URI_PERMISSION);
        // Installers and file managers also claim the folder type; go straight to
        // the system Files UI instead of a chooser.
        try {
            List<ResolveInfo> handlers = context.getPackageManager()
                    .queryIntentActivities(open, PackageManager.MATCH_DEFAULT_ONLY);
            for (ResolveInfo ri : handlers) {
                if (ri.activityInfo == null) continue;
                if (ri.activityInfo.packageName.contains("documentsui")) {
                    open.setClassName(ri.activityInfo.packageName, ri.activityInfo.name);
                    break;
                }
            }
        } catch (Throwable ignored) {
            // Fall back to whatever the system resolves.
        }
        return open;
    }

    private void postBuilt(Notification notification, int notifId, String kind) {
        if (manager == null) return;
        try {
            manager.notify(notifId, notification);
            Log.i(TAG, "Notification posted (" + kind + ", id=" + notifId + ")");
        } catch (SecurityException e) {
            Log.w(TAG, "Notification blocked by POST_NOTIFICATIONS", e);
        }
    }

    /** Active network with internet. A miss keeps the plain link banner. */
    private boolean hasInternet() {
        try {
            ConnectivityManager cm = (ConnectivityManager) context.getSystemService(Context.CONNECTIVITY_SERVICE);
            if (cm == null) return false;
            Network network = cm.getActiveNetwork();
            if (network == null) return false;
            NetworkCapabilities caps = cm.getNetworkCapabilities(network);
            return caps != null && caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET);
        } catch (Throwable t) {
            return false;
        }
    }

    private static String displayHost(String url) {
        try {
            String host = Uri.parse(url).getHost();
            if (host == null || host.isEmpty()) return null;
            if (host.regionMatches(true, 0, "www.", 0, 4)) host = host.substring(4);
            return host;
        } catch (Exception ignored) {
            return null;
        }
    }

    private static String limit(String value, int max) {
        if (value == null) return null;
        String trimmed = value.trim();
        if (trimmed.isEmpty()) return null;
        if (trimmed.length() <= max) return trimmed;
        return trimmed.substring(0, max - 1) + "…";
    }

    /** Banner-sized preview. Rejects tiny or undecodable images. */
    private static Bitmap decodePreview(byte[] data) {
        if (data == null || data.length == 0) return null;
        try {
            BitmapFactory.Options bounds = new BitmapFactory.Options();
            bounds.inJustDecodeBounds = true;
            BitmapFactory.decodeByteArray(data, 0, data.length, bounds);
            if (bounds.outWidth < 8 || bounds.outHeight < 8) return null;
            int sample = 1;
            int maxDim = Math.max(bounds.outWidth, bounds.outHeight);
            while (sample > 0 && maxDim / sample > 1440) sample *= 2;
            if (sample <= 0) sample = 1;
            BitmapFactory.Options opts = new BitmapFactory.Options();
            opts.inSampleSize = sample;
            return BitmapFactory.decodeByteArray(data, 0, data.length, opts);
        } catch (Throwable t) {
            Log.w(TAG, "Could not decode link preview image", t);
            return null;
        }
    }

    public void postImage(java.io.File imageFile, String mimeType, String macName) {
        if (imageFile == null || !imageFile.exists()) return;
        if (!hasPermission() && !grantAttempted) {
            grantAttempted = true;
            grantPermissionViaShizuku();
        }

        Notification.Builder builder;
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            builder = new Notification.Builder(context, channelId);
        } else {
            builder = new Notification.Builder(context);
        }

        String title = macName != null ? macName : "Image from Mac";
        builder.setContentTitle(title)
                .setContentText("Image copied to clipboard")
                .setSmallIcon(R.drawable.ic_ble_only)
                .setAutoCancel(true)
                .setShowWhen(true);

        try {
            BitmapFactory.Options bounds = new BitmapFactory.Options();
            bounds.inJustDecodeBounds = true;
            BitmapFactory.decodeFile(imageFile.getAbsolutePath(), bounds);

            int sample = 1;
            int maxDim = Math.max(bounds.outWidth, bounds.outHeight);
            while (maxDim / (sample * 2) >= 512) {
                sample *= 2;
            }
            BitmapFactory.Options opts = new BitmapFactory.Options();
            opts.inSampleSize = sample;
            opts.inPreferredConfig = Bitmap.Config.RGB_565;
            Bitmap bitmap = BitmapFactory.decodeFile(imageFile.getAbsolutePath(), opts);
            if (bitmap != null) {
                Notification.BigPictureStyle style = new Notification.BigPictureStyle()
                        .bigPicture(bitmap)
                        .setSummaryText("Tap to open • Copied to clipboard");
                builder.setStyle(style);
            }
        } catch (Throwable t) {
            Log.w(TAG, "Could not decode image for notification", t);
        }

        Uri contentUri = Uri.parse("content://" + ClipFileProvider.AUTHORITY + "/" + imageFile.getName());
        Intent viewIntent = new Intent(Intent.ACTION_VIEW);
        viewIntent.setDataAndType(contentUri, mimeType);
        viewIntent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION | Intent.FLAG_ACTIVITY_NEW_TASK);
        PendingIntent viewPending = PendingIntent.getActivity(context, 101, viewIntent, PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        builder.setContentIntent(viewPending);

        // Action 1: "Save to Downloads"
        Intent saveIntent = new Intent(context, SaveImageReceiver.class);
        saveIntent.setAction(SaveImageReceiver.ACTION_SAVE_DOWNLOAD);
        saveIntent.putExtra(SaveImageReceiver.EXTRA_FILE_PATH, imageFile.getAbsolutePath());
        saveIntent.putExtra(SaveImageReceiver.EXTRA_MIME_TYPE, mimeType);
        PendingIntent savePending = PendingIntent.getBroadcast(context, 102, saveIntent, PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.KITKAT_WATCH) {
            builder.addAction(new Notification.Action.Builder(
                    R.drawable.ic_ble_only, "Save to Downloads", savePending).build());
        }

        // Action 2: "Share"
        Intent shareIntent = new Intent(Intent.ACTION_SEND);
        shareIntent.setType(mimeType);
        shareIntent.putExtra(Intent.EXTRA_STREAM, contentUri);
        shareIntent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
        Intent chooser = Intent.createChooser(shareIntent, "Share image");
        chooser.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        PendingIntent sharePending = PendingIntent.getActivity(context, 103, chooser, PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.KITKAT_WATCH) {
            builder.addAction(new Notification.Action.Builder(
                    R.drawable.ic_ble_only, "Share", sharePending).build());
        }

        if (manager == null) return;
        try {
            manager.notify(HANDOVER_ID, builder.build());
            Log.i(TAG, "Image notification posted: " + imageFile.getName());
        } catch (SecurityException e) {
            Log.w(TAG, "Notification blocked by POST_NOTIFICATIONS", e);
        }
    }
}
