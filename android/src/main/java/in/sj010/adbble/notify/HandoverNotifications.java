package in.sj010.adbble.notify;

import in.sj010.adbble.R;
import in.sj010.adbble.provider.ClipFileProvider;
import in.sj010.adbble.receiver.SaveImageReceiver;

import android.app.Notification;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.net.Uri;
import android.os.Build;
import android.util.Log;
import java.util.concurrent.Executor;

import rikka.shizuku.Shizuku;
import moe.shizuku.server.IRemoteProcess;
import moe.shizuku.server.IShizukuService;

public final class HandoverNotifications {
    private static final int HANDOVER_ID = 2001;
    private static final int LINK_ID = 2002;

    private static final String TAG = "HandoverNotifications";

    private final Context context;
    private final NotificationManager manager;
    private final String channelId;
    private final Executor io;
    private boolean grantAttempted;

    public HandoverNotifications(Context context, NotificationManager manager, String channelId, Executor io) {
        this.context = context;
        this.manager = manager;
        this.channelId = channelId;
        this.io = io;
    }

    public void cancel() {
        if (manager == null) return;
        manager.cancel(HANDOVER_ID);
        manager.cancel(LINK_ID);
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
     */
    public void postText(String body, String macName) {
        if (body == null || body.trim().isEmpty()) return;
        String text = body.trim();
        boolean link = isLink(text);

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

        String title = macName != null ? macName : "From Mac";
        if (link) {
            String host = null;
            try {
                host = Uri.parse(text).getHost();
            } catch (Exception ignored) {}
            if (host != null && !host.isEmpty()) {
                title = host;
            }
        }

        builder.setSmallIcon(R.drawable.ic_ble_only)
                .setContentTitle(title)
                .setContentText(link ? "Tap to open" : clipped(text))
                .setStyle(new Notification.BigTextStyle().bigText(text))
                .setAutoCancel(true)
                .setShowWhen(true);

        int notifId = link ? LINK_ID : HANDOVER_ID;

        if (link) {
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
        } else {
            Intent share = new Intent(Intent.ACTION_SEND);
            share.setType("text/plain");
            share.putExtra(Intent.EXTRA_TEXT, text);
            Intent chooser = Intent.createChooser(share, "Share clip");
            chooser.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            builder.setContentIntent(PendingIntent.getActivity(
                    context, 0, chooser,
                    PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE));
        }

        try {
            manager.notify(notifId, builder.build());
            Log.i(TAG, "Notification posted (" + (link ? "link" : "text") + ", id=" + notifId + ")");
        } catch (SecurityException e) {
            Log.w(TAG, "Notification blocked by POST_NOTIFICATIONS", e);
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

        try {
            manager.notify(HANDOVER_ID, builder.build());
            Log.i(TAG, "Image notification posted: " + imageFile.getName());
        } catch (SecurityException e) {
            Log.w(TAG, "Notification blocked by POST_NOTIFICATIONS", e);
        }
    }
}
