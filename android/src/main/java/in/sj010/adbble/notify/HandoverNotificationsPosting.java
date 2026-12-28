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
abstract class HandoverNotificationsPosting extends HandoverNotificationsLinkBanner {
    /**
     * Stream offer for a Mac-local video (LAN HTTP Range, mime=video/*) or a
     * copied browser video link hint (mime=text/html: cancels STREAM_ID and
     * updates LINK_ID after verifying the fetched page title matches).
     * shortcut: title match needs fetchable OG/page title; login-walled pages
     * fall back to the plain link banner without a timestamp.
     */
    public void postStream(String url, String title, String mime, long posSec, String macName) {
        if (url == null || url.isEmpty()) return;
        ensurePermission();
        if (HTML.equals(mime)) {
            pendingHintUrl = url;
            pendingHintAtMs = System.currentTimeMillis();
            if (manager != null) manager.cancel(STREAM_ID);
            int epoch = linkEpoch.incrementAndGet();
            String initialUrl = posSec > 5 ? withYouTubeTimeParam(url, posSec) : url;
            post(linkBanner(initialUrl, macName, null, posSec), LINK_ID, "link");
            fetchPreview(linkEpoch, epoch, url, preview -> {
                String ogTitle = preview.title;
                String host = displayHost(url);
                // SPAs often return the bare site name as og:title on every route; treat it as uninformative.
                boolean genericTitle = blank(ogTitle)
                        || (preview.siteName != null && ogTitle.trim().equalsIgnoreCase(preview.siteName.trim()))
                        || (host != null && ogTitle.trim().equalsIgnoreCase(host));
                boolean matched = blank(title) || genericTitle || titlesMatch(ogTitle, title);
                long verifiedPos = matched ? posSec : 0;
                Log.i(TAG, "hint preview matched=" + matched + " generic=" + genericTitle + " pos=" + verifiedPos
                        + " mr=\"" + title + "\" og=\"" + ogTitle + "\"");
                String openUrl = verifiedPos > 5 ? withYouTubeTimeParam(url, verifiedPos) : url;
                post(linkBanner(openUrl, macName, preview, verifiedPos), LINK_ID, "link-preview");
            });
            return;
        }
        streamEpoch.incrementAndGet();
        post(streamBanner(url, title, mime, posSec, macName, null), STREAM_ID, "stream");
    }
    static String clipped(String text) {
        return text.length() > CLIP_PREVIEW_CHARS ? text.substring(0, CLIP_PREVIEW_CHARS) + "…" : text;
    }
    static String urlKeyIgnoringTime(String raw) {
        if (raw == null) return "";
        try {
            Uri uri = Uri.parse(raw.trim());
            String host = uri.getHost() != null ? uri.getHost().toLowerCase(Locale.US) : "";
            if (host.startsWith("www.")) host = host.substring(4);
            Uri.Builder b = uri.buildUpon().authority(host).fragment(null).clearQuery();
            for (String key : uri.getQueryParameterNames()) {
                if ("t".equals(key)) continue;
                for (String val : uri.getQueryParameters(key)) b.appendQueryParameter(key, val);
            }
            return b.build().toString();
        } catch (RuntimeException e) {
            return raw.trim();
        }
    }
    static boolean urlsMatchIgnoringTime(String a, String b) {
        return urlKeyIgnoringTime(a).equals(urlKeyIgnoringTime(b));
    }
    /**
     * Posts the Mac -> phone handover notification. Links open in the browser.
     * The clip is already staged in the clipboard and history by the receive
     * listener, so this only surfaces the banner.
     *
     * <p>A link is posted with the plain host banner immediately. When the phone
     * has a network, the same id is replaced with the Open Graph title,
     * description, and image. No network, a host, or a failed fetch
     * leaves the plain banner in place.
     */
    public void postText(String body, String macName) {
        if (body == null || body.trim().isEmpty()) return;
        String text = body.trim();
        ensurePermission();

        if (!isLink(text)) {
            linkEpoch.incrementAndGet();
            if (manager != null) manager.cancel(LINK_ID);
            post(new Banner(macName != null ? macName : "From Mac", clipped(text), text)
                    .open(activityPending(0, shareChooser(text))), HANDOVER_ID, "text");
            return;
        }

        if (manager != null) manager.cancel(HANDOVER_ID);
        String hintUrl = pendingHintUrl;
        if (hintUrl != null
                && (System.currentTimeMillis() - pendingHintAtMs) < HINT_DEDUPE_MS
                && urlsMatchIgnoringTime(text, hintUrl)) {
            Log.i(TAG, "postText deduped against pending hint");
            return;
        }
        int epoch = linkEpoch.incrementAndGet();
        post(linkBanner(text, macName, null, 0), LINK_ID, "link");
        fetchPreview(linkEpoch, epoch, text,
                preview -> post(linkBanner(text, macName, preview, 0), LINK_ID, "link-preview"));
    }
    /** DocumentsUI document URI for a folder under `/sdcard`; no FileProvider needed. */
    Intent openFolderIntent(String folder) {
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
    /**
     * One banner when an install finishes on the phone (the Mac installs
     * silently from the desk; Android itself confirms). Tapping opens the
     * newly installed app when it has a launcher entry.
     */
    public void postInstalled(String label, boolean replacing, String pkg, String macName) {
        installed.postInstalled(label, replacing, pkg, macName);
    }
}
