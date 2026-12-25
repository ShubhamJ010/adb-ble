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
public final class HandoverNotifications {
    private static final int HANDOVER_ID = 2001;
    private static final int LINK_ID = 2002;
    private static final int RECEIVED_ID = 2003;
    private static final int STREAM_ID = 2004;
    private static final int MAC_SHARE_ID = 2006;
    static final int INSTALLED_ID = 2007;

    static final String TAG = "HandoverNotifications";
    private static final String HTML = "text/html";
    private static final String VIDEO = "video/*";
    private static final int CLIP_PREVIEW_CHARS = 300;
    private static final int PREVIEW_MAX_PX = 1440;
    private static final int PI_FLAGS =
            PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE;

    final Context context;
    private final NotificationManager manager;
    private final String channelId;
    private final Executor io;
    private final AdbWifi adbWifi;
    private final InstalledNotifier installed;
    private boolean grantAttempted;
    /** Bumped on each clip and on cancel, so a late preview cannot replace a newer notification. */
    private final AtomicInteger linkEpoch = new AtomicInteger();
    /** Bumped on each stream offer and cancel, so a late preview cannot replace a newer banner. */
    private final AtomicInteger streamEpoch = new AtomicInteger();

    /** One banner description: text, optional picture, optional sub text, actions. */
    static final class Banner {
        final String title;
        final String text;
        final String big;
        final List<Notification.Action> actions = new ArrayList<>();
        String sub;
        Bitmap picture;
        PendingIntent open;
        boolean quiet;
        boolean sticky;

        Banner(String title, String text, String big) {
            this.title = title;
            this.text = text;
            this.big = big;
        }

        Banner sub(String value) {
            this.sub = value;
            return this;
        }

        Banner picture(Bitmap value) {
            this.picture = value;
            return this;
        }

        Banner open(PendingIntent value) {
            this.open = value;
            return this;
        }

        Banner action(String label, PendingIntent intent) {
            actions.add(new Notification.Action.Builder(null, label, intent).build());
            return this;
        }

        Banner quiet() {
            this.quiet = true;
            return this;
        }

        Banner sticky() {
            this.sticky = true;
            return this;
        }
    }

    public HandoverNotifications(Context context, NotificationManager manager, String channelId, Executor io, AdbWifi adbWifi) {
        this.context = context;
        this.manager = manager;
        this.channelId = channelId;
        this.io = io;
        this.adbWifi = adbWifi;
        this.installed = new InstalledNotifier(this);
    }

    public void cancel() {
        linkEpoch.incrementAndGet();
        streamEpoch.incrementAndGet();
        if (manager == null) return;
        manager.cancel(HANDOVER_ID);
        manager.cancel(LINK_ID);
        manager.cancel(STREAM_ID);
    }

    public void cancelStream() {
        streamEpoch.incrementAndGet();
        if (manager != null) manager.cancel(STREAM_ID);
    }

    public static boolean isLink(String text) {
        return text.startsWith("http://") || text.startsWith("https://");
    }

    /**
     * Stream offer for a Mac-local video (LAN HTTP Range, mime=video/*) or a
     * copied browser video link hint (mime=text/html: updates LINK_ID directly
     * with "Start from m:ss" instead of posting a second banner).
     */
    public void postStream(String url, String title, String mime, long posSec, String macName) {
        if (url == null || url.isEmpty()) return;
        ensurePermission();
        if (HTML.equals(mime)) {
            if (manager != null) manager.cancel(STREAM_ID);
            int epoch = linkEpoch.incrementAndGet();
            post(linkBanner(url, macName, null, posSec), LINK_ID, "link");
            fetchPreview(linkEpoch, epoch, url,
                    preview -> post(linkBanner(url, macName, preview, posSec), LINK_ID, "link-preview"));
            return;
        }
        streamEpoch.incrementAndGet();
        post(streamBanner(url, title, mime, posSec, macName, null), STREAM_ID, "stream");
    }

    private Banner streamBanner(String url, String title, String mime,
                                long posSec, String macName, LinkPreview preview) {
        boolean web = HTML.equals(mime);
        String name = blank(title) ? (web ? "Link from Mac" : "Video from Mac") : title;
        String verb = web ? "Tap to open" : "Tap to stream";
        String content = posSec > 0
                ? verb + " \u00b7 resume " + clock(posSec)
                : (web ? verb : verb + " from Mac");
        // Route every tap through the service so the Mac learns the offer was
        // opened (0x0F) before the player launches — local files included,
        // else Mac resume can cancel the server under a starting player.
        PendingIntent open = servicePending(STREAM_ID, AdbBleService.ACTION_STREAM_OPEN, intent -> {
            intent.putExtra(AdbBleService.EXTRA_STREAM_URL, url);
            intent.putExtra(AdbBleService.EXTRA_STREAM_MIME,
                    blank(mime) ? (web ? HTML : VIDEO) : mime);
            intent.putExtra(AdbBleService.EXTRA_STREAM_POS, posSec);
            intent.putExtra(AdbBleService.EXTRA_STREAM_TITLE, name);
        });
        Banner banner = new Banner(name, content, content)
                .sub(preview != null ? limit(preview.siteName, 88) : macName)
                .picture(preview != null ? decodePreview(preview.image) : null)
                .open(open)
                .action(web ? "Open" : "Play", open);
        if (preview != null) banner.quiet();
        if (web) {
            banner.action("Copy", servicePending(STREAM_ID + 1, AdbBleService.ACTION_COPY_LINK,
                    intent -> intent.putExtra(AdbBleService.EXTRA_COPY_LINK, url)));
        }
        return banner;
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
        ensurePermission();
        int epoch = linkEpoch.incrementAndGet();

        if (!isLink(text)) {
            if (manager != null) manager.cancel(LINK_ID);
            post(new Banner(macName != null ? macName : "From Mac", clipped(text), text)
                    .open(activityPending(0, shareChooser(text))), HANDOVER_ID, "text");
            return;
        }

        if (manager != null) manager.cancel(HANDOVER_ID);
        post(linkBanner(text, macName, null, 0), LINK_ID, "link");
        fetchPreview(linkEpoch, epoch, text,
                preview -> post(linkBanner(text, macName, preview, 0), LINK_ID, "link-preview"));
    }

    private Intent shareChooser(String text) {
        Intent share = new Intent(Intent.ACTION_SEND);
        share.setType("text/plain");
        share.putExtra(Intent.EXTRA_TEXT, text);
        return Intent.createChooser(share, "Share clip");
    }

    /**
     * {@code preview == null} is the plain banner: host as the title, "Tap to open",
     * and the URL in the expanded text. When {@code explicitPosSec} (or a URL
     * {@code t=} param) is positive, shows "Start from m:ss".
     */
    private Banner linkBanner(String url, String macName, LinkPreview preview, long explicitPosSec) {
        String host = displayHost(url);
        String title = host != null ? host : (macName != null ? macName : "From Mac");
        long posSec = explicitPosSec > 0 ? explicitPosSec : parseTimeParamSec(url);
        String startHint = posSec > 0 ? "Start from " + clock(posSec) : null;
        String content = startHint != null ? startHint : "Tap to open";
        String big = url;
        String sub = null;
        Bitmap picture = null;

        if (preview != null) {
            String pageTitle = limit(preview.title, 88);
            String siteName = limit(preview.siteName, 88);
            String description = limit(preview.description, 120);
            String expanded = limit(preview.description, CLIP_PREVIEW_CHARS);
            String siteOrHost = siteName != null ? siteName : host;
            if (pageTitle != null) {
                title = pageTitle;
            } else if (siteName != null) {
                title = siteName;
            }
            if (description != null) {
                content = startHint != null ? startHint + " \u00b7 " + description : description;
                if (pageTitle != null) sub = siteOrHost;
            } else if (pageTitle != null && siteOrHost != null) {
                content = startHint != null ? startHint + " \u00b7 " + siteOrHost : siteOrHost;
            }
            if (expanded != null) big = startHint != null ? startHint + "\n" + expanded : expanded;
            picture = decodePreview(preview.image);
        }

        PendingIntent open = activityPending(0, new Intent(Intent.ACTION_VIEW, Uri.parse(url)));
        return new Banner(title, content, big)
                .sub(sub)
                .picture(picture)
                .open(open)
                .action("Open", open);
    }

    /** Parses numeric seconds from a URL `t=` query param (e.g. `t=740s` or `t=740`). */
    private static long parseTimeParamSec(String url) {
        try {
            String raw = Uri.parse(url).getQueryParameter("t");
            if (raw == null || raw.isEmpty()) return 0;
            if (raw.endsWith("s") || raw.endsWith("S")) raw = raw.substring(0, raw.length() - 1);
            return Math.max(0, Long.parseLong(raw));
        } catch (RuntimeException e) {
            return 0;
        }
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

    /**
     * One banner when an install finishes on the phone (the Mac installs
     * silently from the desk; Android itself confirms). Tapping opens the
     * newly installed app when it has a launcher entry.
     */
    public void postInstalled(String label, boolean replacing, String pkg, String macName) {
        installed.postInstalled(label, replacing, pkg, macName);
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

    /**
     * The one place a banner becomes a Notification. A picture replaces the
     * summary text; without one the expanded text carries the detail.
     */
    void post(Banner banner, int notifId, String kind) {
        if (manager == null) return;
        Notification.Builder builder = new Notification.Builder(context, channelId)
                .setSmallIcon(R.drawable.ic_ble_only)
                .setAutoCancel(!banner.sticky)
                .setShowWhen(true)
                .setContentTitle(banner.title)
                .setContentText(banner.text);
        if (banner.sub != null) builder.setSubText(banner.sub);
        if (banner.picture != null) {
            builder.setStyle(new Notification.BigPictureStyle()
                    .bigPicture(banner.picture)
                    .setBigContentTitle(banner.title)
                    .setSummaryText(banner.text));
            builder.setLargeIcon(banner.picture);
        } else if (banner.big != null) {
            builder.setStyle(new Notification.BigTextStyle().bigText(banner.big));
        }
        if (banner.quiet) builder.setOnlyAlertOnce(true);
        if (banner.open != null) builder.setContentIntent(banner.open);
        for (Notification.Action action : banner.actions) builder.addAction(action);
        try {
            manager.notify(notifId, builder.build());
            Log.i(TAG, "Notification posted (" + kind + ", id=" + notifId + ")");
        } catch (SecurityException e) {
            Log.w(TAG, "Notification blocked by POST_NOTIFICATIONS", e);
        }
    }

    /**
     * Link/stream preview upgrade. The epoch check drops a late fetch; no
     * network or a private host keeps the plain banner.
     */
    private void fetchPreview(AtomicInteger epoch, int mine, String url, Consumer<LinkPreview> then) {
        if (!LinkPreview.isFetchablePublicUrl(url) || !hasInternet()) return;
        try {
            io.execute(() -> {
                LinkPreview preview = LinkPreview.fetch(url);
                if (mine != epoch.get()) return;
                if (preview == null || !preview.useful()) {
                    Log.i(TAG, "Link preview unavailable, kept plain notification");
                    return;
                }
                then.accept(preview);
            });
        } catch (Throwable t) {
            Log.w(TAG, "Link preview fetch not started", t);
        }
    }

    private PendingIntent servicePending(int requestCode, String action, Consumer<Intent> fill) {
        Intent intent = new Intent(action).setClass(context, AdbBleService.class);
        fill.accept(intent);
        return PendingIntent.getService(context, requestCode, intent, PI_FLAGS);
    }

    private PendingIntent broadcastPending(int requestCode, Class<?> receiver, String action,
                                           Consumer<Intent> fill) {
        Intent intent = new Intent(context, receiver).setAction(action);
        fill.accept(intent);
        return PendingIntent.getBroadcast(context, requestCode, intent, PI_FLAGS);
    }

    PendingIntent activityPending(int requestCode, Intent intent) {
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        return PendingIntent.getActivity(context, requestCode, intent, PI_FLAGS);
    }

    private PendingIntent copyPendingIntent(String value, String label, int requestCode) {
        return broadcastPending(requestCode, MacShareCopyReceiver.class,
                MacShareCopyReceiver.ACTION_COPY, intent -> {
                    intent.putExtra(MacShareCopyReceiver.EXTRA_VALUE, value);
                    intent.putExtra(MacShareCopyReceiver.EXTRA_LABEL, label);
                });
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
        return new Intent(Intent.ACTION_VIEW)
                .setDataAndType(ub.build(), ClipFileProvider.mimeTypeForName(relative, "*/*"))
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
        } catch (RuntimeException e) {
            // Fall back to whatever the system resolves.
            Log.w(TAG, "Folder handler query failed", e);
        }
        return open;
    }

    private void ensurePermission() {
        if (grantAttempted || hasPermission()) return;
        grantAttempted = true;
        // Bounded IO pool: the Shizuku shell call blocks, must never stall handover posts.
        io.execute(adbWifi::grantPostNotifications);
    }

    private boolean hasPermission() {
        return Build.VERSION.SDK_INT < 33
                || context.checkSelfPermission("android.permission.POST_NOTIFICATIONS") == PackageManager.PERMISSION_GRANTED;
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
        } catch (RuntimeException e) {
            return false;
        }
    }

    private static boolean blank(String value) {
        return value == null || value.isEmpty();
    }

    private static String clipped(String text) {
        return text.length() > CLIP_PREVIEW_CHARS ? text.substring(0, CLIP_PREVIEW_CHARS) + "…" : text;
    }

    private static String clock(long sec) {
        return (sec / 60) + ":" + String.format(Locale.US, "%02d", sec % 60);
    }

    private static String displayHost(String url) {
        try {
            String host = Uri.parse(url).getHost();
            if (host == null || host.isEmpty()) return null;
            if (host.regionMatches(true, 0, "www.", 0, 4)) host = host.substring(4);
            return host;
        } catch (RuntimeException e) {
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

    /** Banner-sized bitmap from link-preview bytes. Rejects tiny or undecodable images. */
    private static Bitmap decodePreview(byte[] data) {
        if (data == null || data.length == 0) return null;
        try {
            BitmapFactory.Options bounds = new BitmapFactory.Options();
            bounds.inJustDecodeBounds = true;
            BitmapFactory.decodeByteArray(data, 0, data.length, bounds);
            int sample = sampleFor(bounds);
            if (sample == 0) return null;
            BitmapFactory.Options opts = new BitmapFactory.Options();
            opts.inSampleSize = sample;
            opts.inPreferredConfig = Bitmap.Config.RGB_565;
            return BitmapFactory.decodeByteArray(data, 0, data.length, opts);
        } catch (RuntimeException e) {
            Log.w(TAG, "Could not decode preview image", e);
            return null;
        }
    }

    /** Banner-sized bitmap from a staged clip image. */
    private static Bitmap decodeFile(File file) {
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

    /** Power-of-two sample that keeps at least {@link #PREVIEW_MAX_PX}; 0 when too small. */
    private static int sampleFor(BitmapFactory.Options bounds) {
        if (bounds.outWidth < 8 || bounds.outHeight < 8) return 0;
        int sample = 1;
        int maxDim = Math.max(bounds.outWidth, bounds.outHeight);
        while (maxDim / (sample * 2) >= PREVIEW_MAX_PX) sample *= 2;
        return sample;
    }
}
