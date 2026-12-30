package in.sj010.adbble.notify;

import in.sj010.adbble.R;
import in.sj010.adbble.service.AdbBleService;

import android.app.Notification;
import android.app.PendingIntent;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.net.Uri;
import android.os.Build;
import android.util.Log;

import java.util.ArrayList;
import java.util.List;
import java.util.function.Consumer;

final class HandoverNotificationsPreview {
    private final HandoverNotificationsSupport support;

    HandoverNotificationsPreview(HandoverNotificationsSupport support) {
        this.support = support;
    }

    /** Power-of-two sample that keeps at least {@link HandoverNotificationsSupport#PREVIEW_MAX_PX}; 0 when too small. */
    static int sampleFor(BitmapFactory.Options bounds) {
        if (bounds.outWidth < 8 || bounds.outHeight < 8) return 0;
        int sample = 1;
        int maxDim = Math.max(bounds.outWidth, bounds.outHeight);
        while (maxDim / (sample * 2) >= HandoverNotificationsSupport.PREVIEW_MAX_PX) sample *= 2;
        return sample;
    }
    /** Banner-sized bitmap from link-preview bytes. Rejects tiny or undecodable images. */
    static Bitmap decodePreview(byte[] data) {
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
            Log.w(HandoverNotificationsSupport.TAG, "Could not decode preview image", e);
            return null;
        }
    }
    PendingIntent servicePending(int requestCode, String action, Consumer<Intent> fill) {
        Intent intent = new Intent(action).setClass(support.context, AdbBleService.class);
        fill.accept(intent);
        return PendingIntent.getService(support.context, requestCode, intent, HandoverNotificationsSupport.PI_FLAGS);
    }
    static String limit(String value, int max) {
        if (value == null) return null;
        String trimmed = value.trim();
        if (trimmed.isEmpty()) return null;
        if (trimmed.length() <= max) return trimmed;
        return trimmed.substring(0, max - 1) + "…";
    }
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
    Banner streamBanner(String url, String title, String mime,
                                long posSec, String macName, LinkPreview preview) {
        String name = HandoverNotificationsSupport.blank(title) ? "Video from Mac" : title;
        String verb = "Tap to stream";
        String content = posSec > 0
                ? verb + " \u00b7 resume " + HandoverNotificationsSupport.clock(posSec)
                : verb + " from Mac";
        // Route every tap through the service so the Mac learns the offer was
        // opened (0x0F) before the player launches — local files included,
        // else Mac resume can cancel the server under a starting player.
        PendingIntent open = servicePending(HandoverNotificationsSupport.STREAM_ID,
                AdbBleService.ACTION_STREAM_OPEN, intent -> {
            intent.putExtra(AdbBleService.EXTRA_STREAM_URL, url);
            intent.putExtra(AdbBleService.EXTRA_STREAM_MIME,
                    HandoverNotificationsSupport.blank(mime) ? HandoverNotificationsSupport.VIDEO : mime);
            intent.putExtra(AdbBleService.EXTRA_STREAM_POS, posSec);
            intent.putExtra(AdbBleService.EXTRA_STREAM_TITLE, name);
        });
        Banner banner = new Banner(name, content, content)
                .sub(preview != null ? limit(preview.siteName, 88) : macName)
                .picture(preview != null ? decodePreview(preview.image) : null)
                .open(open)
                .action("Play", open);
        if (preview != null) banner.quiet();
        return banner;
    }
    boolean hasPermission() {
        return Build.VERSION.SDK_INT < 33
                || support.context.checkSelfPermission("android.permission.POST_NOTIFICATIONS") == PackageManager.PERMISSION_GRANTED;
    }
    void ensurePermission() {
        if (support.grantAttempted || hasPermission()) return;
        support.grantAttempted = true;
        // Bounded IO pool: the Shizuku shell call blocks, must never stall handover posts.
        support.io.execute(support.adbWifi::grantPostNotifications);
    }
    /**
     * The one place a banner becomes a Notification. A picture replaces the
     * summary text; without one the expanded text carries the detail.
     */
    void post(Banner banner, int notifId, String kind) {
        if (support.manager == null) return;
        Notification.Builder builder = new Notification.Builder(support.context, support.channelId)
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
            support.manager.notify(notifId, builder.build());
            Log.i(HandoverNotificationsSupport.TAG, "Notification posted (" + kind + ", id=" + notifId + ")");
        } catch (SecurityException e) {
            Log.w(HandoverNotificationsSupport.TAG, "Notification blocked by POST_NOTIFICATIONS", e);
        }
    }
    static String displayHost(String url) {
        try {
            String host = Uri.parse(url).getHost();
            if (host == null || host.isEmpty()) return null;
            if (host.regionMatches(true, 0, "www.", 0, 4)) host = host.substring(4);
            return host;
        } catch (RuntimeException e) {
            return null;
        }
    }
    PendingIntent activityPending(int requestCode, Intent intent) {
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        Intent wrapper = new Intent(support.context, HandoverOpenActivity.class)
                .putExtra(HandoverOpenActivity.EXTRA_TARGET_INTENT, intent);
        return PendingIntent.getActivity(support.context, requestCode, wrapper, HandoverNotificationsSupport.PI_FLAGS);
    }
}
