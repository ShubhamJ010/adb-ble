package in.sj010.adbble.notify;

import in.sj010.adbble.protocol.CborCodec;

import android.app.Notification;
import android.content.ComponentName;
import android.content.Context;
import android.media.MediaMetadata;
import android.media.session.MediaController;
import android.media.session.MediaSessionManager;
import android.media.session.PlaybackState;
import android.os.Handler;
import android.service.notification.StatusBarNotification;
import android.util.Log;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ExecutorService;

/**
 * Bridges the phone's active media session to the Mac as CB06 `MSG_MEDIA`
 * frames and runs the Mac's play/pause/skip commands. Split out of
 * {@link NotificationForwarder}: nothing here captures notifications, and its
 * state (session, artwork key, last signature) never leaks into that path.
 */
final class MediaSessionRelay {
    private static final String TAG = "MediaSessionRelay";
    private static final String CLEARED_MEDIA_SIG = "__CLEARED__";

    private final NotificationForwarder owner;
    private final Handler handler;
    private final ExecutorService worker;

    private MediaSessionManager sessionManager;
    private MediaController controller;
    private boolean listenerRegistered = false;
    private String lastArtKey = "";
    private String lastArtHash = null;
    private String lastEmittedSig = "";

    private final MediaController.Callback callback = new MediaController.Callback() {
        @Override
        public void onPlaybackStateChanged(PlaybackState state) {
            emitCurrent();
        }

        @Override
        public void onMetadataChanged(MediaMetadata metadata) {
            emitCurrent();
        }

        @Override
        public void onSessionDestroyed() {
            if (rebindFromActiveSessions()) return;
            controller = null;
            emitCleared();
        }
    };

    private final MediaSessionManager.OnActiveSessionsChangedListener sessionsListener = this::bind;

    MediaSessionRelay(NotificationForwarder owner) {
        this.owner = owner;
        this.handler = owner.handler();
        this.worker = owner.worker();
    }

    /** Current session, for artwork lookups; null when nothing plays. */
    MediaController controller() {
        return controller;
    }

    /**
     * Capture-path hook: an ongoing transport notification may carry artwork the
     * bound session still lacks.
     */
    void refreshFromNotification(StatusBarNotification sbn) {
        Notification n = sbn.getNotification();
        if (lastArtHash != null || controller == null || n == null) return;
        if (!sbn.isOngoing() && !Notification.CATEGORY_TRANSPORT.equals(n.category)) return;
        String pkg = sbn.getPackageName();
        if (pkg == null || !pkg.equals(controller.getPackageName())) return;
        emitCurrent();
    }

    /**
     * Some OEMs keep a paused session briefly after the user swipes the media
     * notification away; re-bind so the Mac hides it instead of holding it.
     */
    void handleTransportRemoved(StatusBarNotification sbn) {
        String pkg = sbn.getPackageName();
        if (!owner.isForwardingEnabled() || controller == null || pkg == null
                || !pkg.equals(controller.getPackageName())) {
            return;
        }
        Notification n = sbn.getNotification();
        boolean transport = n != null && (Notification.CATEGORY_TRANSPORT.equals(n.category)
                || (n.extras != null && n.extras.containsKey(Notification.EXTRA_MEDIA_SESSION)));
        if (!transport) return;
        PlaybackState ps = controller.getPlaybackState();
        if (ps != null && ps.getState() == PlaybackState.STATE_PLAYING) return;
        if (rebindFromActiveSessions()) return;
        emitCleared();
    }

    /** Follows notification forwarding: no frames while it is off. */
    void setEnabled(boolean enabled) {
        if (enabled) {
            start();
        } else {
            teardown();
        }
    }

    void teardown() {
        listenerRegistered = false;
        clearController();
        if (sessionManager != null) {
            try {
                sessionManager.removeOnActiveSessionsChangedListener(sessionsListener);
            } catch (RuntimeException e) {
                Log.w(TAG, "Media listener remove failed", e);
            }
        }
        lastArtKey = "";
        lastArtHash = null;
        lastEmittedSig = "";
    }

    /** Mac transport command: play / pause / next / prev. */
    void execute(String cmd) {
        MediaController current = controller;
        if (current == null || cmd == null) return;
        MediaController.TransportControls tc = current.getTransportControls();
        switch (cmd) {
            case "play": tc.play(); break;
            case "pause": tc.pause(); break;
            case "next": tc.skipToNext(); break;
            case "prev": tc.skipToPrevious(); break;
            default: break;
        }
    }

    /** Idempotent pause for mirror-end safety; false if no session is bound. */
    boolean pause() {
        MediaController current = controller;
        if (current == null) return false;
        current.getTransportControls().pause();
        return true;
    }

    private void start() {
        if (listenerRegistered) return;
        try {
            sessionManager = (MediaSessionManager) owner.getSystemService(Context.MEDIA_SESSION_SERVICE);
            if (sessionManager == null) return;
            sessionManager.addOnActiveSessionsChangedListener(sessionsListener, component(), handler);
            listenerRegistered = true;
            bind(sessionManager.getActiveSessions(component()));
        } catch (RuntimeException e) {
            Log.w(TAG, "MediaSession setup skipped", e);
        }
    }

    private ComponentName component() {
        return new ComponentName(owner, NotificationForwarder.class);
    }

    private boolean rebindFromActiveSessions() {
        MediaSessionManager manager = sessionManager;
        if (manager == null) return false;
        try {
            bind(manager.getActiveSessions(component()));
            return true;
        } catch (RuntimeException e) {
            Log.w(TAG, "Active session read failed", e);
            return false;
        }
    }

    private void clearController() {
        MediaController current = controller;
        controller = null;
        if (current == null) return;
        try {
            current.unregisterCallback(callback);
        } catch (RuntimeException e) {
            Log.w(TAG, "Media callback unregister failed", e);
        }
    }

    private void bind(List<MediaController> controllers) {
        clearController();
        // Drop our own sessions: MacMediaNotifier's fake session mirrors Mac
        // playback — forwarding it would echo Mac media back to the Mac.
        List<MediaController> external = new ArrayList<>();
        if (controllers != null) {
            for (MediaController mc : controllers) {
                if (!owner.getPackageName().equals(mc.getPackageName())) external.add(mc);
            }
        }
        if (external.isEmpty()) {
            emitCleared();
            return;
        }
        MediaController picked = external.get(0);
        for (MediaController mc : external) {
            PlaybackState ps = mc.getPlaybackState();
            if (ps != null && ps.getState() == PlaybackState.STATE_PLAYING) {
                picked = mc;
                break;
            }
        }
        controller = picked;
        controller.registerCallback(callback, handler);
        emitCurrent();
    }

    private void emitCleared() {
        worker.execute(this::emitClearedOnWorker);
    }

    private void emitClearedOnWorker() {
        lastArtKey = "";
        lastArtHash = null;
        if (!owner.isForwardingEnabled()) {
            lastEmittedSig = "";
            return;
        }
        if (lastEmittedSig.isEmpty() || CLEARED_MEDIA_SIG.equals(lastEmittedSig)) return;
        lastEmittedSig = CLEARED_MEDIA_SIG;
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("track", "");
        m.put("artist", "");
        m.put("playing", false);
        owner.emitFrame(NotificationForwarder.MSG_MEDIA, m);
    }

    private void emitCurrent() {
        if (!owner.isForwardingEnabled()) return;
        final MediaController mc = controller;
        if (mc == null) {
            emitCleared();
            return;
        }
        worker.execute(() -> {
            try {
                MediaMetadata meta = mc.getMetadata();
                PlaybackState ps = mc.getPlaybackState();
                int pbState = ps != null ? ps.getState() : PlaybackState.STATE_NONE;
                if (meta == null || pbState == PlaybackState.STATE_NONE || pbState == PlaybackState.STATE_STOPPED) {
                    emitClearedOnWorker();
                    return;
                }
                String track = NotificationMeta.safeStr(meta.getString(MediaMetadata.METADATA_KEY_TITLE));
                String artist = NotificationMeta.safeStr(meta.getString(MediaMetadata.METADATA_KEY_ARTIST));
                if (track.isEmpty() && artist.isEmpty()) {
                    emitClearedOnWorker();
                    return;
                }
                long durMs = meta.getLong(MediaMetadata.METADATA_KEY_DURATION);
                // ps is non-null past the STATE_NONE check above.
                long posMs = ps.getPosition();
                boolean playing = ps.getState() == PlaybackState.STATE_PLAYING;

                String pkg = mc.getPackageName();
                String artKey = pkg + "|" + track + "|" + artist;
                if (!artKey.equals(lastArtKey)) {
                    lastArtKey = artKey;
                    lastArtHash = null;
                }
                String artHash = lastArtHash;
                if (artHash == null) {
                    artHash = owner.assets().prepareAlbumArtHash(meta, pkg, track, artist);
                    lastArtHash = artHash;
                }

                int posSec = Math.max(0, (int) (posMs / 1000L));
                int durSec = Math.max(0, (int) (durMs / 1000L));
                String sig = artKey + "|" + playing + "|" + posSec + "|" + durSec
                        + "|" + (artHash != null ? artHash : "");
                if (sig.equals(lastEmittedSig)) return;
                lastEmittedSig = sig;

                Map<String, Object> m = new LinkedHashMap<>();
                m.put("app", CborCodec.appHash16(pkg));
                m.put("pkg", pkg);
                m.put("track", NotificationMeta.clamp(track, 100));
                m.put("artist", NotificationMeta.clamp(artist, 80));
                m.put("playing", playing);
                m.put("pos", posSec);
                m.put("dur", durSec);
                if (artHash != null) {
                    m.put("ah", artHash);
                }
                owner.emitFrame(NotificationForwarder.MSG_MEDIA, m);
            } catch (Throwable t) {
                Log.w(TAG, "Error emitting media state", t);
            }
        });
    }
}
