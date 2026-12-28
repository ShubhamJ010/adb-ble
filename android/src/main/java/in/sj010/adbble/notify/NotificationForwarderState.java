package in.sj010.adbble.notify;

import in.sj010.adbble.IdlePool;
import in.sj010.adbble.protocol.CborCodec;
import in.sj010.adbble.service.AdbBleService;
import in.sj010.adbble.transfer.NotifAssets;
import in.sj010.adbble.usage.UsageTracker;

import android.app.Notification;
import android.app.NotificationManager;
import android.app.RemoteInput;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.PackageManager;
import android.database.Cursor;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.Canvas;
import android.graphics.drawable.BitmapDrawable;
import android.graphics.drawable.Drawable;
import android.graphics.drawable.Icon;
import android.net.Uri;
import android.os.BatteryManager;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.PowerManager;
import android.provider.ContactsContract;
import android.service.notification.NotificationListenerService;
import android.service.notification.StatusBarNotification;
import android.telecom.TelecomManager;
import android.telephony.TelephonyManager;
import android.util.Log;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileOutputStream;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutorService;

/**
 * Headless NotificationListenerService bridging top-5 app notifications,
 * inline RemoteInput replies, notification images, contact photos,
 * screen-state gating, DND awareness, calls, battery alerts, and media controls.
 */
abstract class NotificationForwarderState extends NotificationListenerService {
    static final String TAG = "NotificationForwarder";
    public static final byte MSG_NOTIF = 0x01;
    public static final byte MSG_BATCH = 0x06;
    public static final byte MSG_DELTA = 0x07;
    public static final byte MSG_REMOVED = 0x08;
    public static final byte MSG_CALL = 0x09;
    public static final byte MSG_MEDIA = 0x0A;
    public static final byte MSG_SCREEN = 0x0B;
    public static final byte MSG_BATTERY = 0x0C;
    static final long BATCH_WINDOW_MS = 500L;
    static final long DEDUP_WINDOW_MS = 30_000L;
    static final int DEDUP_RING_MAX = 20;
    static final int ACTIVE_NOTIF_MAX = 20;
    static volatile NotificationForwarder sInstance;
    abstract NotificationForwarder self();
    final Handler handler = new Handler(Looper.getMainLooper());
    final ExecutorService worker = IdlePool.fixed(1);
    MediaSessionRelay media;
    NotifAssets assets;
    /** Active notifications kept for RemoteInput reply, mark-read, dismiss, and delta diff. */
    final Map<String, ActiveNotifRecord> activeNotifs = new ConcurrentHashMap<>();
    /** Bounded notifKey -> pkg cache for all posted notifications (even non-top-5) so removals score accurately. */
    final Map<String, String> seenNotifPkgs = Collections.synchronizedMap(
            new LinkedHashMap<String, String>(256, 0.75f, true) {
                @Override
                protected boolean removeEldestEntry(Map.Entry<String, String> eldest) {
                    return size() > 256;
                }
            }
    );
    /** Circular dedup ring: hash -> timestampMs. */
    final LinkedHashMap<String, Long> dedupRing = new LinkedHashMap<>();
    private final Object dedupLock = new Object();
    Object dedupLock() { return dedupLock; }
    /** 500ms batch queue. */
    final List<Map<String, Object>> batchQueue = new ArrayList<>();
    final Runnable flushBatchRunnable = this::flushBatch;
    BroadcastReceiver systemReceiver;
    volatile boolean screenGateEnabled = true;
    volatile boolean dndSyncEnabled = true;
    volatile boolean forwardingEnabled = false;
    volatile int lastLowBatteryThreshold = 100;
    volatile String lastCallState = TelephonyManager.EXTRA_STATE_IDLE;
    volatile boolean listenerConnected = false;
    public static NotificationForwarder getInstance() {
        return sInstance;
    }
    public void materializeNotifImage(String key) {
        assets.materializeNotifImage(key);
    }
    public void materializeContactPhoto(String hash) {
        assets.materializeContactPhoto(hash);
    }
    public void materializeAlbumArt(String hash) {
        assets.materializeAlbumArt(hash);
    }
    /**
     * Current playback position (sec) when the active media session belongs to
     * a YouTube app; 0 otherwise. Used as the simple same-app timestamp fallback
     * when copying a YouTube URL on Android (no browser tab-URL API on Android).
     */
    public long getYouTubePlaybackPosSec() {
        android.media.session.MediaController mc = media.controller();
        if (mc == null) return 0;
        String pkg = mc.getPackageName();
        if (pkg == null || !pkg.toLowerCase(java.util.Locale.US).contains("youtube")) return 0;
        android.media.session.PlaybackState ps = mc.getPlaybackState();
        if (ps == null) return 0;
        int state = ps.getState();
        if (state != android.media.session.PlaybackState.STATE_PLAYING
                && state != android.media.session.PlaybackState.STATE_PAUSED) {
            return 0;
        }
        long posSec = Math.max(0L, ps.getPosition() / 1000L);
        return posSec > 5 ? posSec : 0;
    }
    @Override
    public void onCreate() {
        super.onCreate();
        media = new MediaSessionRelay(self());
        assets = new NotifAssets(this, this::getActiveNotifications, media::controller);
        sInstance = self();
        Log.i(TAG, "NotificationForwarder created");
    }
    void notifyDeviceChange() {
        AdbBleService svc = AdbBleService.getInstance();
        if (svc != null && svc.isMacConnected()) svc.onDeviceNotificationsChanged();
    }
    @Override
    public void onListenerConnected() {
        super.onListenerConnected();
        listenerConnected = true;
        Log.i(TAG, "NotificationListenerService connected");
        AdbBleService svc = AdbBleService.getInstance();
        if (svc != null) {
            svc.onNotifListenerStateChanged(true);
            notifyDeviceChange();
        }
    }
    void unregisterSystemReceivers() {
        if (systemReceiver != null) {
            try { unregisterReceiver(systemReceiver); } catch (IllegalArgumentException e) { Log.w(TAG, "unregisterReceiver failed", e); }
            systemReceiver = null;
        }
        lastLowBatteryThreshold = 100;
        lastCallState = TelephonyManager.EXTRA_STATE_IDLE;
    }
    @Override
    public void onListenerDisconnected() {
        listenerConnected = false;
        media.teardown();
        unregisterSystemReceivers();
        Log.i(TAG, "NotificationListenerService disconnected");
        AdbBleService svc = AdbBleService.getInstance();
        if (svc != null) {
            svc.onNotifListenerStateChanged(false);
            notifyDeviceChange();
        }
        super.onListenerDisconnected();
    }
    @Override
    public void onDestroy() {
        sInstance = null;
        listenerConnected = false;
        handler.removeCallbacksAndMessages(null);
        media.teardown();
        unregisterSystemReceivers();
        worker.shutdownNow();
        super.onDestroy();
    }
    public boolean cancelAllActiveNotifications() {
        if (!listenerConnected) {
            Log.w(TAG, "Cannot clear notifications: listener is disconnected");
            return false;
        }
        try {
            cancelAllNotifications();
            Log.i(TAG, "Cleared all active notifications on Mac request");
            notifyDeviceChange();
            return true;
        } catch (RuntimeException e) {
            Log.e(TAG, "Failed to clear active notifications", e);
            return false;
        }
    }
    boolean isVisibleNotification(StatusBarNotification sbn, RankingMap rm, Ranking ranking, String ownPkg) {
        if (sbn == null) return false;
        String pkg = sbn.getPackageName();
        if (pkg == null || pkg.equals(ownPkg)) return false;
        Notification n = sbn.getNotification();
        if (n == null) return false;
        if (sbn.isOngoing() || (n.flags & Notification.FLAG_GROUP_SUMMARY) != 0) return false;
        if (rm != null && rm.getRanking(sbn.getKey(), ranking)) {
            if (ranking.getImportance() < NotificationManager.IMPORTANCE_DEFAULT) return false;
        } else if (n.priority < Notification.PRIORITY_DEFAULT) {
            return false;
        }
        return true;
    }
    boolean isScreenOn() {
        PowerManager pm = (PowerManager) getSystemService(Context.POWER_SERVICE);
        return pm != null && pm.isInteractive();
    }
    void emitFrame(byte msgType, Object payload) {
        AdbBleService svc = AdbBleService.getInstance();
        if (svc == null) return;
        byte[] frame = CborCodec.encodeFrame(msgType, payload);
        svc.sendNotifFrameToMac(frame);
    }
    void flushBatch() {
        if (batchQueue.isEmpty()) return;
        if (batchQueue.size() == 1) {
            Map<String, Object> single = batchQueue.remove(0);
            emitFrame(MSG_NOTIF, single);
        } else {
            List<Map<String, Object>> list = new ArrayList<>(batchQueue);
            batchQueue.clear();
            emitFrame(MSG_BATCH, list);
        }
    }
}
