package in.sj010.adbble.notify;

import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.net.Uri;
import android.util.Log;

import java.util.List;
import java.util.Locale;

final class HandoverNotificationsPosting {
    private final HandoverNotificationsSupport support;
    private final HandoverNotificationsPreview previewHelper;
    private final HandoverNotificationsLinkBanner linkHelper;
    private final InstalledNotifier installed;

    HandoverNotificationsPosting(HandoverNotificationsSupport support,
                                 HandoverNotificationsPreview previewHelper,
                                 HandoverNotificationsLinkBanner linkHelper,
                                 InstalledNotifier installed) {
        this.support = support;
        this.previewHelper = previewHelper;
        this.linkHelper = linkHelper;
        this.installed = installed;
    }

    /**
     * Stream offer for a Mac-local video (LAN HTTP Range, mime=video/*) or a
     * copied browser video link hint (mime=text/html: cancels STREAM_ID and
     * updates LINK_ID after verifying the fetched page title matches).
     * shortcut: title match needs fetchable OG/page title; login-walled pages
     * fall back to the plain link banner without a timestamp.
     */
    void postStream(String url, String title, String mime, long posSec, String macName) {
        if (url == null || url.isEmpty()) return;
        previewHelper.ensurePermission();
        if (HandoverNotificationsSupport.HTML.equals(mime)) {
            support.pendingHintUrl = url;
            support.pendingHintAtMs = System.currentTimeMillis();
            if (support.manager != null) support.manager.cancel(HandoverNotificationsSupport.STREAM_ID);
            int epoch = support.linkEpoch.incrementAndGet();
            String initialUrl = posSec > 5 ? HandoverNotificationsLinkBanner.withYouTubeTimeParam(url, posSec) : url;
            previewHelper.post(linkHelper.linkBanner(initialUrl, macName, null, posSec),
                    HandoverNotificationsSupport.LINK_ID, "link");
            support.fetchPreview(support.linkEpoch, epoch, url, preview -> {
                String ogTitle = preview.title;
                String host = HandoverNotificationsPreview.displayHost(url);
                // SPAs often return the bare site name as og:title on every route; treat it as uninformative.
                boolean genericTitle = isGenericOgTitle(ogTitle, preview.siteName, host);
                boolean matched = HandoverNotificationsSupport.blank(title)
                        || genericTitle
                        || HandoverNotificationsSupport.titlesMatch(ogTitle, title);
                long verifiedPos = matched ? posSec : 0;
                Log.i(HandoverNotificationsSupport.TAG, "hint preview matched=" + matched + " generic=" + genericTitle + " pos=" + verifiedPos
                        + " mr=\"" + title + "\" og=\"" + ogTitle + "\"");
                String openUrl = verifiedPos > 5 ? HandoverNotificationsLinkBanner.withYouTubeTimeParam(url, verifiedPos) : url;
                previewHelper.post(linkHelper.linkBanner(openUrl, macName, preview, verifiedPos),
                        HandoverNotificationsSupport.LINK_ID, "link-preview");
            });
            return;
        }
        support.streamEpoch.incrementAndGet();
        previewHelper.post(previewHelper.streamBanner(url, title, mime, posSec, macName, null),
                HandoverNotificationsSupport.STREAM_ID, "stream");
    }
    private static boolean isGenericOgTitle(String ogTitle, String siteName, String host) {
        if (HandoverNotificationsSupport.blank(ogTitle)) return true;
        String normalized = ogTitle.trim().toLowerCase(Locale.US);
        if (siteName != null && normalized.equals(siteName.trim().toLowerCase(Locale.US))) return true;
        if (host == null || host.isEmpty()) return false;
        String hostLower = host.trim().toLowerCase(Locale.US);
        if (normalized.equals(hostLower)) return true;
        // SPAs often return bare brand name ("Miruro") without og:site_name ("miruro.cx").
        int dot = hostLower.indexOf('.');
        return dot > 0 && normalized.equals(hostLower.substring(0, dot));
    }

    static String clipped(String text) {
        return text.length() > HandoverNotificationsSupport.CLIP_PREVIEW_CHARS
                ? text.substring(0, HandoverNotificationsSupport.CLIP_PREVIEW_CHARS) + "…" : text;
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
    void postText(String body, String macName) {
        if (body == null || body.trim().isEmpty()) return;
        String text = body.trim();
        previewHelper.ensurePermission();

        if (!HandoverNotificationsSupport.isLink(text)) {
            support.linkEpoch.incrementAndGet();
            if (support.manager != null) support.manager.cancel(HandoverNotificationsSupport.LINK_ID);
            previewHelper.post(new HandoverNotificationsPreview.Banner(macName != null ? macName : "From Mac", clipped(text), text)
                    .open(previewHelper.activityPending(0, linkHelper.shareChooser(text))),
                    HandoverNotificationsSupport.HANDOVER_ID, "text");
            return;
        }

        if (support.manager != null) support.manager.cancel(HandoverNotificationsSupport.HANDOVER_ID);
        String hintUrl = support.pendingHintUrl;
        if (hintUrl != null
                && (System.currentTimeMillis() - support.pendingHintAtMs) < HandoverNotificationsSupport.HINT_DEDUPE_MS
                && urlsMatchIgnoringTime(text, hintUrl)) {
            Log.i(HandoverNotificationsSupport.TAG, "postText deduped against pending hint");
            return;
        }
        int epoch = support.linkEpoch.incrementAndGet();
        previewHelper.post(linkHelper.linkBanner(text, macName, null, 0),
                HandoverNotificationsSupport.LINK_ID, "link");
        support.fetchPreview(support.linkEpoch, epoch, text,
                preview -> previewHelper.post(linkHelper.linkBanner(text, macName, preview, 0),
                        HandoverNotificationsSupport.LINK_ID, "link-preview"));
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
            List<ResolveInfo> handlers = support.context.getPackageManager()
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
            Log.w(HandoverNotificationsSupport.TAG, "Folder handler query failed", e);
        }
        return open;
    }
    /**
     * One banner when an install finishes on the phone (the Mac installs
     * silently from the desk; Android itself confirms). Tapping opens the
     * newly installed app when it has a launcher entry.
     */
    void postInstalled(String label, boolean replacing, String pkg, String macName) {
        installed.postInstalled(label, replacing, pkg, macName);
    }
}
