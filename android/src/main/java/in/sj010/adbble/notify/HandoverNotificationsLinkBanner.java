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
abstract class HandoverNotificationsLinkBanner extends HandoverNotificationsPreview {
    /** Parses numeric seconds from a URL `t=` query param (e.g. `t=740s` or `t=740`). */
    static long parseTimeParamSec(String url) {
        try {
            String raw = Uri.parse(url).getQueryParameter("t");
            if (raw == null || raw.isEmpty()) return 0;
            if (raw.endsWith("s") || raw.endsWith("S")) raw = raw.substring(0, raw.length() - 1);
            return Math.max(0, Long.parseLong(raw));
        } catch (RuntimeException e) {
            return 0;
        }
    }
    static String stripSiteSuffix(String title, String site) {
        if (title == null || site == null || site.isEmpty()) return title;
        String trimmed = title.trim();
        String lower = trimmed.toLowerCase(Locale.US);
        String siteLower = site.toLowerCase(Locale.US);
        for (String sep : new String[]{" | ", " - ", " \u2013 ", " \u2014 "}) {
            String suffix = sep + siteLower;
            if (lower.endsWith(suffix) && trimmed.length() > suffix.length()) {
                return trimmed.substring(0, trimmed.length() - suffix.length()).trim();
            }
        }
        return trimmed;
    }
    /**
     * {@code preview == null} is the plain banner: host as the title, "Tap to open",
     * and the URL in the expanded text. When {@code explicitPosSec} (or a URL
     * {@code t=} param) is positive, shows "Resume m:ss" as the body line and
     * "Open · m:ss" on the action so description text never hides it.
     */
    Banner linkBanner(String url, String macName, LinkPreview preview, long explicitPosSec) {
        String host = displayHost(url);
        String title = host != null ? host : (macName != null ? macName : "From Mac");
        long posSec = explicitPosSec > 0 ? explicitPosSec : parseTimeParamSec(url);
        String startHint = posSec > 0 ? "Resume " + clock(posSec) : null;
        LinkContent content = buildLinkContent(preview, url, host, startHint, title);
        String openLabel = posSec > 0 ? "Open \u00b7 " + clock(posSec) : "Open";
        PendingIntent open = activityPending(0, new Intent(Intent.ACTION_VIEW, Uri.parse(url)));
        return new Banner(content.title, content.content, content.big)
                .sub(content.sub)
                .picture(content.picture)
                .open(open)
                .action(openLabel, open);
    }
    private static final class LinkContent {
        String title;
        String content;
        String big;
        String sub;
        Bitmap picture;
    }
    private static LinkContent buildLinkContent(LinkPreview preview, String url, String host,
                                                String startHint, String title) {
        LinkContent out = new LinkContent();
        out.title = title;
        out.content = startHint != null ? startHint : "Tap to open";
        out.big = startHint != null ? startHint + "\n" + url : url;
        if (preview == null) return out;
        String siteName = limit(preview.siteName, 88);
        String siteOrHost = siteName != null ? siteName : host;
        String pageTitle = limit(stripSiteSuffix(preview.title, siteOrHost), 88);
        if (pageTitle != null) {
            out.title = pageTitle;
            out.sub = siteOrHost;
        } else if (siteName != null) {
            out.title = siteName;
        }
        applyPreviewText(out, preview, url, siteOrHost, pageTitle, startHint);
        out.picture = decodePreview(preview.image);
        return out;
    }
    private static void applyPreviewText(LinkContent out, LinkPreview preview, String url,
                                         String siteOrHost, String pageTitle, String startHint) {
        String description = limit(preview.description, 120);
        String expanded = limit(preview.description, CLIP_PREVIEW_CHARS);
        if (startHint != null) {
            out.content = startHint;
            out.big = startHint + "\n" + (expanded != null ? expanded : url);
        } else if (description != null) {
            out.content = description;
            if (expanded != null) out.big = expanded;
        } else if (pageTitle != null && siteOrHost != null) {
            out.content = siteOrHost;
        }
    }
    static String withYouTubeTimeParam(String raw, long posSec) {
        try {
            Uri uri = Uri.parse(raw.trim());
            String host = uri.getHost() != null ? uri.getHost().toLowerCase(Locale.US) : "";
            String path = uri.getPath() != null ? uri.getPath() : "";
            boolean isYt = "youtu.be".equals(host) || (host.contains("youtube.com") && path.startsWith("/watch"));
            if (!isYt) return raw;
            Uri.Builder b = uri.buildUpon().clearQuery();
            for (String key : uri.getQueryParameterNames()) {
                if ("t".equals(key)) continue;
                for (String val : uri.getQueryParameters(key)) b.appendQueryParameter(key, val);
            }
            b.appendQueryParameter("t", posSec + "s");
            return b.build().toString();
        } catch (RuntimeException e) {
            return raw;
        }
    }
    Intent shareChooser(String text) {
        Intent share = new Intent(Intent.ACTION_SEND);
        share.setType("text/plain");
        share.putExtra(Intent.EXTRA_TEXT, text);
        return Intent.createChooser(share, "Share clip");
    }
}
