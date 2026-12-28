package in.sj010.adbble.notify;

import android.app.Notification;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.graphics.Bitmap;
import android.media.MediaMetadata;
import android.media.session.MediaSession;
import android.media.session.PlaybackState;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.util.Log;

import in.sj010.adbble.R;
import in.sj010.adbble.service.AdbBleService;

/**
 * Mirror of the Mac's system Now Playing (any app: browser tabs, Spotify,
 * local players) as a native Android media notification. The MediaSession is
 * a token carrier only — no audio plays here; actions round-trip over BLE
 * (frame 0x0E) to the Mac, which sends the real transport command.
 */
public final class MacMediaNotifier {
    private static final int NOTIF_ID = 2005;
    private static final String TAG = "MacMediaNotifier";

    private final Context context;
    private final NotificationManager manager;
    private final String channelId;
    private MediaSession session;

    public MacMediaNotifier(Context context, NotificationManager manager, String channelId) {
        this.context = context;
        this.manager = manager;
        this.channelId = channelId;
    }

    /** Created on first post so the session stays inactive while mirror is off. */
    private MediaSession session() {
        if (session == null) {
            session = new MediaSession(context, "AdbBleMacMedia");
            // post() runs on handoverExecutor (no Looper); without an explicit
            // Handler setCallback NPEs on Looper.myLooper() and kills the process.
            session.setCallback(new MediaSession.Callback() {
                @Override
                public void onPlay() { command("play"); }
                @Override
                public void onPause() { command("pause"); }
                @Override
                public void onSkipToNext() { command("next"); }
                @Override
                public void onSkipToPrevious() { command("prev"); }
            }, new Handler(Looper.getMainLooper()));
        }
        session.setActive(true);
        return session;
    }

    private void command(String cmd) {
        AdbBleService svc = AdbBleService.getInstance();
        if (svc != null) svc.sendMacMediaCommand(cmd);
    }

    public void post(String title, String artist, boolean playing,
                     long posSec, long durSec, String macName) {
        if (manager == null || title == null || title.isEmpty()) {
            cancel();
            return;
        }
        // posSec is already extrapolated to Mac send time; anchor it at
        // receive time below (elapsedRealtime) — no cross-clock math.
        long posMs = Math.max(0, posSec * 1000L);
        if (durSec > 0) posMs = Math.min(posMs, durSec * 1000L);

        MediaSession session = session();
        MediaMetadata.Builder meta = new MediaMetadata.Builder()
                .putString(MediaMetadata.METADATA_KEY_TITLE, title)
                .putString(MediaMetadata.METADATA_KEY_ARTIST, artist != null ? artist : "");
        if (durSec > 0) meta.putLong(MediaMetadata.METADATA_KEY_DURATION, durSec * 1000L);
        session.setMetadata(meta.build());

        int state = playing ? PlaybackState.STATE_PLAYING : PlaybackState.STATE_PAUSED;
        session.setPlaybackState(new PlaybackState.Builder()
                .setActions(PlaybackState.ACTION_PLAY | PlaybackState.ACTION_PAUSE
                        | PlaybackState.ACTION_PLAY_PAUSE | PlaybackState.ACTION_SKIP_TO_NEXT
                        | PlaybackState.ACTION_SKIP_TO_PREVIOUS)
                .setState(state, posMs, playing ? 1.0f : 0.0f, SystemClock.elapsedRealtime())
                .build());

        Notification notification = buildNotification(session, title, artist, playing, macName);
        try {
            manager.notify(NOTIF_ID, notification);
        } catch (SecurityException e) {
            Log.w(TAG, "Mac media notification blocked", e);
            // session() already setActive(true); undo it or the fake session
            // stays discoverable forever (cancel() could not clear it).
            try { session.setActive(false); } catch (Throwable ignored) {}
        }
    }
    private Notification buildNotification(MediaSession session, String title, String artist,
                                           boolean playing, String macName) {
        Notification.Builder builder = new Notification.Builder(context, channelId);
        String sub = macName != null && !macName.isEmpty() ? macName + " · Mac" : "Mac";
        builder.setSmallIcon(R.drawable.ic_ble_only)
                .setContentTitle(title)
                .setContentText(artist != null ? artist : "")
                .setSubText(sub)
                .setShowWhen(false)
                .setOngoing(true)
                .setVisibility(Notification.VISIBILITY_PUBLIC);
        Notification.MediaStyle style = new Notification.MediaStyle()
                .setMediaSession(session.getSessionToken())
                .setShowActionsInCompactView(0, 1, 2);
        builder.setStyle(style);
        builder.addAction(actionIntent("prev", android.R.drawable.ic_media_previous, "Previous"));
        builder.addAction(playing
                ? actionIntent("pause", android.R.drawable.ic_media_pause, "Pause")
                : actionIntent("play", android.R.drawable.ic_media_play, "Play"));
        builder.addAction(actionIntent("next", android.R.drawable.ic_media_next, "Next"));
        return builder.build();
    }

    private Notification.Action actionIntent(String cmd, int icon, String label) {
        Intent intent = new Intent(AdbBleService.ACTION_MAC_MEDIA_CMD);
        intent.setClass(context, AdbBleService.class);
        intent.putExtra(AdbBleService.EXTRA_MAC_MEDIA_CMD, cmd);
        PendingIntent pi = PendingIntent.getService(context, cmd.hashCode(), intent,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        return new Notification.Action.Builder(icon, label, pi).build();
    }

    public void cancel() {
        if (manager != null) manager.cancel(NOTIF_ID);
        if (session != null) {
            try {
                session.setPlaybackState(new PlaybackState.Builder()
                        .setState(PlaybackState.STATE_NONE, 0, 0).build());
                session.setActive(false);
            } catch (Throwable ignored) {}
        }
    }
}
