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
abstract class HandoverNotificationsSupport {
    static final int HANDOVER_ID = 2001;
    static final int LINK_ID = 2002;
    static final int RECEIVED_ID = 2003;
    static final int STREAM_ID = 2004;
    static final int MAC_SHARE_ID = 2006;
    static final int INSTALLED_ID = 2007;
    static final String TAG = "HandoverNotifications";
    static final String HTML = "text/html";
    static final String VIDEO = "video/*";
    static final int CLIP_PREVIEW_CHARS = 300;
    static final int PREVIEW_MAX_PX = 1440;
    static final int PI_FLAGS =
            PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE;
    Context context;
    NotificationManager manager;
    String channelId;
    Executor io;
    AdbWifi adbWifi;
    InstalledNotifier installed;
    boolean grantAttempted;
    /** Bumped on each clip and on cancel, so a late preview cannot replace a newer notification. */
    final AtomicInteger linkEpoch = new AtomicInteger();
    /** Bumped on each stream offer and cancel, so a late preview cannot replace a newer banner. */
    final AtomicInteger streamEpoch = new AtomicInteger();
    static final long HINT_DEDUPE_MS = 5000L;
    volatile String pendingHintUrl;
    volatile long pendingHintAtMs;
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
    /** Active network with internet. A miss keeps the plain link banner. */
    boolean hasInternet() {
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
    /**
     * Link/stream preview upgrade. The epoch check drops a late fetch; no
     * network or a host keeps the plain banner.
     */
    void fetchPreview(AtomicInteger epoch, int mine, String url, Consumer<LinkPreview> then) {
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
    static java.util.Set<String> titleTokens(String lower) {
        java.util.Set<String> out = new java.util.HashSet<>();
        for (String tok : lower.split("[^a-z0-9]+")) {
            if (tok.length() >= 2 || (tok.length() == 1 && Character.isDigit(tok.charAt(0)))) {
                out.add(tok);
            }
        }
        return out;
    }
    static String cleanedTabTitle(String title) {
        if (title == null) return "";
        String t = title.trim().replaceFirst("^\\(\\d+\\)\\s*", "");
        if (t.endsWith(" - YouTube")) t = t.substring(0, t.length() - " - YouTube".length());
        return t.trim();
    }
    static boolean titlesMatch(String a, String b) {
        String x = cleanedTabTitle(a);
        String y = cleanedTabTitle(b);
        if (x.equals(y)) return !x.isEmpty();
        if (Math.min(x.length(), y.length()) < 4) return false;
        String xl = x.toLowerCase(Locale.US);
        String yl = y.toLowerCase(Locale.US);
        if (xl.contains(yl) || yl.contains(xl)) return true;
        java.util.Set<String> tx = titleTokens(xl);
        java.util.Set<String> ty = titleTokens(yl);
        if (tx.isEmpty() || ty.isEmpty()) return false;
        boolean txSmaller = tx.size() <= ty.size();
        java.util.Set<String> small = txSmaller ? tx : ty;
        java.util.Set<String> large = txSmaller ? ty : tx;
        int hits = 0;
        for (String tok : small) {
            if (large.contains(tok)) {
                hits++;
            } else if (tok.chars().allMatch(Character::isDigit)) {
                // Different episode/part number means a different video.
                return false;
            }
        }
        return hits >= 2 && hits * 5 >= small.size() * 3;
    }
    static boolean blank(String value) {
        return value == null || value.isEmpty();
    }
    static String clock(long sec) {
        return (sec / 60) + ":" + String.format(Locale.US, "%02d", sec % 60);
    }
}
