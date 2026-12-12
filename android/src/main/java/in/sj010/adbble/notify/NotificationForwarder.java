package in.sj010.adbble.notify;

import in.sj010.adbble.protocol.CborCodec;
import in.sj010.adbble.service.AdbPortService;
import in.sj010.adbble.transfer.NotifAssets;
import in.sj010.adbble.usage.UsageTracker;

import android.app.Notification;
import android.app.NotificationManager;
import android.app.RemoteInput;
import android.content.BroadcastReceiver;
import android.content.ComponentName;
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
import android.media.MediaMetadata;
import android.media.session.MediaController;
import android.media.session.MediaSessionManager;
import android.media.session.PlaybackState;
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
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;

/**
 * Headless NotificationListenerService bridging top-5 app notifications,
 * inline RemoteInput replies, notification images, contact photos,
 * screen-state gating, DND awareness, calls, battery alerts, and media controls.
 */
public class NotificationForwarder extends NotificationListenerService {
    private static final String TAG = "NotificationForwarder";

    public static final byte MSG_NOTIF = 0x01;
    public static final byte MSG_BATCH = 0x06;
    public static final byte MSG_DELTA = 0x07;
    public static final byte MSG_REMOVED = 0x08;
    public static final byte MSG_CALL = 0x09;
    public static final byte MSG_MEDIA = 0x0A;
    public static final byte MSG_SCREEN = 0x0B;
    public static final byte MSG_BATTERY = 0x0C;

    private static final long BATCH_WINDOW_MS = 500L;
    private static final long DEDUP_WINDOW_MS = 30_000L;
    private static final int DEDUP_RING_MAX = 20;
    private static final int ACTIVE_NOTIF_MAX = 20;

    private static volatile NotificationForwarder sInstance;

    private final Handler handler = new Handler(Looper.getMainLooper());
    private final ExecutorService worker = newIdleTimeoutExecutor();
    private final NotifAssets assets = new NotifAssets(
            this, this::getActiveNotifications, () -> this.activeMediaController);

    private static ExecutorService newIdleTimeoutExecutor() {
        ThreadPoolExecutor exec = new ThreadPoolExecutor(
                1, 1, 60L, TimeUnit.SECONDS, new LinkedBlockingQueue<>());
        exec.allowCoreThreadTimeOut(true);
        return exec;
    }

    /** Active notifications kept for RemoteInput reply, mark-read, dismiss, and delta diff. */
    private final Map<String, ActiveNotifRecord> activeNotifs = new ConcurrentHashMap<>();
    /** Bounded notifKey -> pkg cache for all posted notifications (even non-top-5) so removals score accurately. */
    private final Map<String, String> seenNotifPkgs = Collections.synchronizedMap(
            new LinkedHashMap<String, String>(256, 0.75f, true) {
                @Override
                protected boolean removeEldestEntry(Map.Entry<String, String> eldest) {
                    return size() > 256;
                }
            }
    );
    /** Circular dedup ring: hash -> timestampMs. */
    private final LinkedHashMap<String, Long> dedupRing = new LinkedHashMap<>();
    /** 500ms batch queue. */
    private final List<Map<String, Object>> batchQueue = new ArrayList<>();
    private final Runnable flushBatchRunnable = this::flushBatch;

    private BroadcastReceiver systemReceiver;
    private MediaSessionManager mediaSessionManager;
    private MediaController activeMediaController;
    private final MediaController.Callback mediaCallback = new MediaController.Callback() {
        @Override
        public void onPlaybackStateChanged(PlaybackState state) {
            emitCurrentMediaState();
        }

        @Override
        public void onMetadataChanged(MediaMetadata metadata) {
            emitCurrentMediaState();
        }

        @Override
        public void onSessionDestroyed() {
            if (mediaSessionManager != null) {
                try {
                    ComponentName cn = new ComponentName(NotificationForwarder.this, NotificationForwarder.class);
                    bindPrimaryMediaController(mediaSessionManager.getActiveSessions(cn));
                    return;
                } catch (Throwable ignored) {}
            }
            activeMediaController = null;
            emitClearedMediaState();
        }
    };
    private final MediaSessionManager.OnActiveSessionsChangedListener sessionsListener = controllers -> {
        bindPrimaryMediaController(controllers);
    };

    private static final String CLEARED_MEDIA_SIG = "__CLEARED__";

    private volatile boolean screenGateEnabled = true;
    private volatile boolean dndSyncEnabled = true;
    private volatile boolean forwardingEnabled = false;
    private volatile int lastLowBatteryThreshold = 100;
    private volatile String lastCallState = TelephonyManager.EXTRA_STATE_IDLE;
    private volatile boolean listenerConnected = false;
    private boolean mediaListenerRegistered = false;
    private volatile String lastMediaArtKey = "";
    private volatile String lastMediaArtHash = null;
    private volatile String lastEmittedMediaSig = "";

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

    @Override
    public void onCreate() {
        super.onCreate();
        sInstance = this;
        Log.i(TAG, "NotificationForwarder created");
    }

    @Override
    public void onListenerConnected() {
        super.onListenerConnected();
        listenerConnected = true;
        Log.i(TAG, "NotificationListenerService connected");
        AdbPortService svc = AdbPortService.getInstance();
        if (svc != null) {
            svc.onNotifListenerStateChanged(true);
            if (svc.isMacConnected()) {
                svc.onDeviceNotificationsChanged();
            }
        }
    }

    @Override
    public void onListenerDisconnected() {
        listenerConnected = false;
        teardownMediaSessionListener();
        unregisterSystemReceivers();
        Log.i(TAG, "NotificationListenerService disconnected");
        AdbPortService svc = AdbPortService.getInstance();
        if (svc != null) {
            svc.onNotifListenerStateChanged(false);
            if (svc.isMacConnected()) {
                svc.onDeviceNotificationsChanged();
            }
        }
        super.onListenerDisconnected();
    }

    @Override
    public void onDestroy() {
        sInstance = null;
        listenerConnected = false;
        handler.removeCallbacksAndMessages(null);
        teardownMediaSessionListener();
        unregisterSystemReceivers();
        worker.shutdownNow();
        super.onDestroy();
    }

    public boolean isListenerConnected() {
        return listenerConnected;
    }

    public boolean cancelAllActiveNotifications() {
        if (!listenerConnected) {
            Log.w(TAG, "Cannot clear notifications: listener is disconnected");
            return false;
        }
        try {
            cancelAllNotifications();
            Log.i(TAG, "Cleared all active notifications on Mac request");
            AdbPortService svc = AdbPortService.getInstance();
            if (svc != null) {
                svc.onDeviceNotificationsChanged();
            }
            return true;
        } catch (RuntimeException e) {
            Log.e(TAG, "Failed to clear active notifications", e);
            return false;
        }
    }

    public int countVisibleNotifications() {
        if (!listenerConnected) return 0;
        try {
            StatusBarNotification[] active = getActiveNotifications();
            if (active == null) return 0;
            RankingMap rm = getCurrentRanking();
            Ranking ranking = new Ranking();
            String ownPkg = getPackageName();
            int count = 0;
            for (StatusBarNotification sbn : active) {
                if (sbn == null) continue;
                String pkg = sbn.getPackageName();
                if (pkg == null || pkg.equals(ownPkg)) continue;
                Notification n = sbn.getNotification();
                if (n == null) continue;
                if (sbn.isOngoing() || (n.flags & Notification.FLAG_GROUP_SUMMARY) != 0) continue;
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N && rm != null && rm.getRanking(sbn.getKey(), ranking)) {
                    if (ranking.getImportance() < NotificationManager.IMPORTANCE_DEFAULT) continue;
                } else if (n.priority < Notification.PRIORITY_DEFAULT) {
                    continue;
                }
                count++;
            }
            return count;
        } catch (Throwable t) {
            return 0;
        }
    }

    public void setForwardingEnabled(boolean enabled) {
        this.forwardingEnabled = enabled;
        handler.post(() -> {
            if (forwardingEnabled && listenerConnected) {
                registerSystemReceivers();
                setupMediaSessionListener();
                emitScreenState();
                emitCurrentMediaState();
            } else {
                teardownMediaSessionListener();
                unregisterSystemReceivers();
                if (!forwardingEnabled) {
                    batchQueue.clear();
                    handler.removeCallbacks(flushBatchRunnable);
                }
            }
        });
    }

    public void setScreenGateEnabled(boolean enabled) {
        this.screenGateEnabled = enabled;
    }

    public void setDndSyncEnabled(boolean enabled) {
        this.dndSyncEnabled = enabled;
    }

    public List<String> getActivePackageHints() {
        List<String> pkgs = new ArrayList<>();
        try {
            StatusBarNotification[] active = getActiveNotifications();
            RankingMap rm = getCurrentRanking();
            Ranking ranking = new Ranking();
            if (active != null) {
                for (StatusBarNotification sbn : active) {
                    if (sbn == null || sbn.getPackageName() == null || sbn.isOngoing()) continue;
                    Notification n = sbn.getNotification();
                    if (n == null || NotificationMeta.isNoisyCategory(n)) continue;
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N && rm != null && rm.getRanking(sbn.getKey(), ranking)) {
                        if (ranking.getImportance() <= NotificationManager.IMPORTANCE_LOW) continue;
                    }
                    pkgs.add(sbn.getPackageName());
                }
            }
        } catch (Throwable ignored) {}
        return pkgs;
    }

    // MARK: - Notification Capture

    @Override
    public void onNotificationPosted(StatusBarNotification sbn) {
        if (sbn == null) return;
        Notification n = sbn.getNotification();
        if (n == null) return;

        // Refresh media state from an ongoing/transport notification only if art isn't resolved yet
        if (forwardingEnabled
                && lastMediaArtHash == null
                && activeMediaController != null
                && (sbn.isOngoing() || Notification.CATEGORY_TRANSPORT.equals(n.category))
                && sbn.getPackageName() != null
                && sbn.getPackageName().equals(activeMediaController.getPackageName())) {
            emitCurrentMediaState();
        }

        // Ignore ongoing silent/progress-only foreground service banners except calls
        boolean isCall = Notification.CATEGORY_CALL.equals(n.category);
        if (!isCall && (sbn.isOngoing() || (n.flags & Notification.FLAG_GROUP_SUMMARY) != 0)) {
            return;
        }

        // Ignore promotional, recommendation, service, progress, and transport noise
        if (!isCall && NotificationMeta.isNoisyCategory(n)) {
            return;
        }

        // Ignore low/min importance channels (silent feeds, weather, ambient promos)
        if (!isCall && isLowImportance(sbn, n)) {
            return;
        }

        AdbPortService svc = AdbPortService.getInstance();
        String pkg = sbn.getPackageName();
        UsageTracker tracker = svc != null ? svc.getUsageTracker() : null;
        if (!isCall && tracker != null && pkg != null) {
            String key = sbn.getKey();
            boolean isNewPost = !seenNotifPkgs.containsKey(key);
            seenNotifPkgs.put(key, pkg);
            boolean interactiveType = Notification.CATEGORY_MESSAGE.equals(n.category)
                    || Notification.CATEGORY_EMAIL.equals(n.category)
                    || Notification.CATEGORY_EVENT.equals(n.category)
                    || NotificationMeta.findReplyAction(n) != null;
            tracker.recordNotifPosted(pkg, interactiveType, isNewPost);
        }
        if (svc != null && svc.isMacConnected()) {
            svc.onDeviceNotificationsChanged();
        }

        if (svc == null || !svc.isMacConnected() || !forwardingEnabled) return;

        // Special handling: incoming call notification gives us reliable caller name
        if (isCall) {
            handleCallNotification(sbn);
            return;
        }

        if (tracker == null) return;
        tracker.refreshIfStale();
        if (!tracker.isAppAllowed(pkg)) return;

        // Screen-state gating: phone screen ON -> user looking at phone -> drop
        if (screenGateEnabled && isScreenOn()) {
            return;
        }

        // DND sync gate
        if (dndSyncEnabled && isBlockedByDnd(n)) {
            return;
        }

        Bundle extras = n.extras != null ? n.extras : Bundle.EMPTY;
        String title = NotificationMeta.safeStr(extras.getCharSequence(Notification.EXTRA_TITLE));
        CharSequence bigText = extras.getCharSequence(Notification.EXTRA_BIG_TEXT);
        CharSequence text = bigText != null ? bigText : extras.getCharSequence(Notification.EXTRA_TEXT);
        String body = NotificationMeta.safeStr(text);
        if (title.isEmpty() && body.isEmpty()) return;

        String key = sbn.getKey();
        String bodyHash = NotificationMeta.sha1Short(title + "\n" + body);
        Notification.Action replyAction = NotificationMeta.findReplyAction(n);
        Notification.Action markReadAction = NotificationMeta.findMarkReadAction(n);

        // Delta update check for existing notification key
        ActiveNotifRecord prev = activeNotifs.get(key);
        if (prev != null) {
            if (bodyHash.equals(prev.lastBodyHash)) {
                return;
            }
            activeNotifs.put(key, new ActiveNotifRecord(pkg, bodyHash, replyAction, markReadAction));
            Map<String, Object> delta = new LinkedHashMap<>();
            delta.put("nk", key);
            delta.put("t", NotificationMeta.clamp(title, 120));
            delta.put("b", NotificationMeta.clamp(body, 600));
            emitFrame(MSG_DELTA, delta);
            return;
        }

        // Dedup ring check (pkg + title + body within 30s)
        String dedupKey = NotificationMeta.sha1Short(pkg + "|" + title + "|" + body);
        long now = System.currentTimeMillis();
        synchronized (dedupRing) {
            Long seenAt = dedupRing.get(dedupKey);
            if (seenAt != null && (now - seenAt) < DEDUP_WINDOW_MS) {
                return;
            }
            dedupRing.put(dedupKey, now);
            while (dedupRing.size() > DEDUP_RING_MAX) {
                Iterator<String> it = dedupRing.keySet().iterator();
                if (it.hasNext()) { it.next(); it.remove(); }
            }
        }

        // Bound active cache
        if (activeNotifs.size() >= ACTIVE_NOTIF_MAX) {
            Iterator<String> it = activeNotifs.keySet().iterator();
            if (it.hasNext()) { it.next(); it.remove(); }
        }
        activeNotifs.put(key, new ActiveNotifRecord(pkg, bodyHash, replyAction, markReadAction));

        // Build full CBOR payload off main binder path if images/contacts need extraction
        final StatusBarNotification sbnRef = sbn;
        worker.execute(() -> buildAndQueueNotification(sbnRef, svc, tracker));
    }

    private void buildAndQueueNotification(StatusBarNotification sbn, AdbPortService svc, UsageTracker tracker) {
        Notification n = sbn.getNotification();
        Bundle extras = n.extras != null ? n.extras : Bundle.EMPTY;
        String pkg = sbn.getPackageName();
        UsageTracker.AppEntry appEntry = tracker.resolveEntry(pkg);

        String title = NotificationMeta.clamp(NotificationMeta.safeStr(extras.getCharSequence(Notification.EXTRA_TITLE)), 120);
        CharSequence bigText = extras.getCharSequence(Notification.EXTRA_BIG_TEXT);
        CharSequence rawText = bigText != null ? bigText : extras.getCharSequence(Notification.EXTRA_TEXT);
        String body = NotificationMeta.clamp(NotificationMeta.safeStr(rawText), 600);

        String senderName = NotificationMeta.extractSenderName(extras, title);
        String contactHash = assets.prepareContactPhotoHash(extras, sbn.getKey(), senderName);
        String imgKey = assets.prepareNotifImageKey(extras, sbn.getKey(), sbn.getPostTime());

        boolean hasRemoteInput = NotificationMeta.findReplyAction(n) != null;
        boolean hasMarkRead = NotificationMeta.findMarkReadAction(n) != null;

        int prio = NotificationMeta.mapPriority(n);
        String cat = NotificationMeta.mapCategory(n);

        Map<String, Object> m = new LinkedHashMap<>();
        m.put("h", appEntry.hash);
        m.put("pkg", pkg);
        m.put("app", appEntry.label);
        m.put("t", title);
        m.put("b", body);
        m.put("ts", (int) (sbn.getPostTime() / 1000L));
        m.put("p", prio);
        m.put("iv", appEntry.versionCode);
        m.put("nk", sbn.getKey());
        m.put("ri", hasRemoteInput);
        m.put("mr", hasMarkRead);
        m.put("ct", cat);
        if (!senderName.isEmpty()) m.put("sn", NotificationMeta.clamp(senderName, 64));
        if (imgKey != null) {
            m.put("img", true);
            m.put("ih", imgKey);
        }
        if (contactHash != null) {
            m.put("cp", true);
            m.put("ch", contactHash);
        }

        // High priority messaging or first event queues into 500ms batch window
        handler.post(() -> enqueueBatch(m));
    }

    private void enqueueBatch(Map<String, Object> notifMap) {
        batchQueue.add(notifMap);
        handler.removeCallbacks(flushBatchRunnable);
        if (batchQueue.size() >= 6) {
            flushBatch();
        } else {
            handler.postDelayed(flushBatchRunnable, BATCH_WINDOW_MS);
        }
    }

    private void flushBatch() {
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

    @Override
    public void onNotificationRemoved(StatusBarNotification sbn, RankingMap rankingMap, int reason) {
        if (sbn == null) return;
        String key = sbn.getKey();
        boolean had = activeNotifs.remove(key) != null;
        String cachedPkg = seenNotifPkgs.remove(key);
        String pkg = sbn.getPackageName() != null ? sbn.getPackageName() : cachedPkg;

        if (pkg != null) {
            AdbPortService svc = AdbPortService.getInstance();
            if (svc != null && svc.isMacConnected()) {
                svc.onDeviceNotificationsChanged();
            }
            if (reason == REASON_CLICK) {
                recordInteractionAndMaybePush(svc, pkg, 5);
            } else if ((reason == REASON_CANCEL || reason == REASON_CANCEL_ALL)
                    && svc != null && svc.getUsageTracker() != null) {
                if (svc.getUsageTracker().recordDismiss(pkg, 1)) {
                    svc.broadcastNotifConfigIfSubscribed();
                }
            }
        } else {
            AdbPortService svc = AdbPortService.getInstance();
            if (svc != null && svc.isMacConnected()) {
                svc.onDeviceNotificationsChanged();
            }
        }

        if (had && forwardingEnabled) {
            Map<String, Object> m = new LinkedHashMap<>();
            m.put("nk", key);
            emitFrame(MSG_REMOVED, m);
        }

        // Some OEMs keep a paused/stopped MediaController briefly after the user
        // swipes away the media notification; re-check active sessions so Mac hides it.
        if (forwardingEnabled && activeMediaController != null
                && pkg != null && pkg.equals(activeMediaController.getPackageName())) {
            Notification n = sbn.getNotification();
            boolean isTransport = n != null && (Notification.CATEGORY_TRANSPORT.equals(n.category)
                    || (n.extras != null && n.extras.containsKey(Notification.EXTRA_MEDIA_SESSION)));
            if (isTransport) {
                PlaybackState ps = activeMediaController.getPlaybackState();
                if (ps == null || ps.getState() != PlaybackState.STATE_PLAYING) {
                    if (mediaSessionManager != null) {
                        try {
                            ComponentName cn = new ComponentName(this, NotificationForwarder.class);
                            bindPrimaryMediaController(mediaSessionManager.getActiveSessions(cn));
                            return;
                        } catch (Throwable ignored) {}
                    }
                    emitClearedMediaState();
                }
            }
        }
    }

    // MARK: - Actions from Mac (Reply / Dismiss / Mark Read / Call / Media)

    public void handleCommandFromMac(byte opcode, Map<String, Object> payload) {
        switch (opcode) {
            case 0x02: { // Dismiss notification
                String nk = NotificationMeta.strVal(payload, "nk");
                if (nk != null) {
                    ActiveNotifRecord rec = activeNotifs.remove(nk);
                    String pkg = rec != null ? rec.pkg : seenNotifPkgs.remove(nk);
                    AdbPortService svc = AdbPortService.getInstance();
                    if (pkg != null && svc != null && svc.getUsageTracker() != null) {
                        svc.getUsageTracker().recordDismiss(pkg, 1);
                    }
                    try { cancelNotification(nk); } catch (Throwable t) { Log.w(TAG, "cancelNotification failed", t); }
                }
                break;
            }
            case 0x10: { // Inline reply via RemoteInput
                String nk = NotificationMeta.strVal(payload, "nk");
                String replyText = NotificationMeta.strVal(payload, "text");
                if (nk != null && replyText != null && !replyText.isEmpty()) {
                    executeInlineReply(nk, replyText);
                }
                break;
            }
            case 0x11: { // Mark as read
                String nk = NotificationMeta.strVal(payload, "nk");
                if (nk != null) {
                    executeMarkRead(nk);
                }
                break;
            }
            case 0x12: { // Call answer / reject
                String action = NotificationMeta.strVal(payload, "action");
                executeCallAction(action);
                break;
            }
            case 0x13: { // Media transport control
                String cmd = NotificationMeta.strVal(payload, "cmd");
                executeMediaCommand(cmd);
                break;
            }
            default:
                break;
        }
    }

    private void executeInlineReply(String notifKey, String replyText) {
        ActiveNotifRecord rec = activeNotifs.get(notifKey);
        if (rec == null || rec.replyAction == null || rec.replyAction.actionIntent == null) return;
        RemoteInput[] inputs = rec.replyAction.getRemoteInputs();
        if (inputs == null || inputs.length == 0) return;

        try {
            Intent fill = new Intent();
            Bundle results = new Bundle();
            for (RemoteInput ri : inputs) {
                results.putCharSequence(ri.getResultKey(), replyText);
            }
            RemoteInput.addResultsToIntent(inputs, fill, results);
            rec.replyAction.actionIntent.send(this, 0, fill);
            recordInteractionAndMaybePush(AdbPortService.getInstance(), rec.pkg, 6);
            Log.i(TAG, "Sent inline reply via RemoteInput for key=" + notifKey);
        } catch (Throwable t) {
            Log.w(TAG, "Failed sending RemoteInput reply", t);
        }
    }

    private void executeMarkRead(String notifKey) {
        ActiveNotifRecord rec = activeNotifs.get(notifKey);
        String pkg = rec != null ? rec.pkg : seenNotifPkgs.get(notifKey);
        if (rec != null && rec.markReadAction != null && rec.markReadAction.actionIntent != null) {
            try {
                rec.markReadAction.actionIntent.send(this, 0, null);
                activeNotifs.remove(notifKey);
                recordInteractionAndMaybePush(AdbPortService.getInstance(), pkg, 4);
                Log.i(TAG, "Fired mark-read action for key=" + notifKey);
                return;
            } catch (Throwable t) {
                Log.w(TAG, "Mark-read action send failed", t);
            }
        }
        // Only update interaction stats when no native Mark-Read action exists;
        // do not cancelNotification() so notifications kept on the phone stay intact.
        activeNotifs.remove(notifKey);
        if (pkg != null) {
            recordInteractionAndMaybePush(AdbPortService.getInstance(), pkg, 4);
        }
    }

    private void recordInteractionAndMaybePush(AdbPortService svc, String pkg, int weight) {
        if (svc == null || pkg == null) return;
        UsageTracker tracker = svc.getUsageTracker();
        if (tracker == null) return;
        if (tracker.recordInteraction(pkg, weight)) {
            svc.broadcastNotifConfigIfSubscribed();
        }
    }

    private void executeCallAction(String action) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) return;
        try {
            TelecomManager tm = (TelecomManager) getSystemService(Context.TELECOM_SERVICE);
            if (tm == null) return;
            if ("accept".equals(action)) {
                tm.acceptRingingCall();
            } else if ("reject".equals(action)) {
                tm.endCall();
            }
        } catch (Throwable t) {
            Log.w(TAG, "Call action failed (" + action + ")", t);
        }
    }

    private void executeMediaCommand(String cmd) {
        if (activeMediaController == null || cmd == null) return;
        MediaController.TransportControls tc = activeMediaController.getTransportControls();
        switch (cmd) {
            case "play": tc.play(); break;
            case "pause": tc.pause(); break;
            case "next": tc.skipToNext(); break;
            case "prev": tc.skipToPrevious(); break;
            default: break;
        }
    }

    // MARK: - System Receivers (Screen, Battery, Calls)

    private void registerSystemReceivers() {
        if (systemReceiver != null) return;
        systemReceiver = new BroadcastReceiver() {
            @Override
            public void onReceive(Context context, Intent intent) {
                if (intent == null || intent.getAction() == null) return;
                String act = intent.getAction();
                if (Intent.ACTION_SCREEN_ON.equals(act)) {
                    emitScreenState(true, false);
                } else if (Intent.ACTION_SCREEN_OFF.equals(act)) {
                    emitScreenState(false, false);
                } else if (Intent.ACTION_BATTERY_CHANGED.equals(act)) {
                    handleBatteryIntent(intent);
                } else if (TelephonyManager.ACTION_PHONE_STATE_CHANGED.equals(act)) {
                    handlePhoneStateIntent(intent);
                }
            }
        };
        IntentFilter filter = new IntentFilter();
        filter.addAction(Intent.ACTION_SCREEN_ON);
        filter.addAction(Intent.ACTION_SCREEN_OFF);
        filter.addAction(Intent.ACTION_BATTERY_CHANGED);
        filter.addAction(TelephonyManager.ACTION_PHONE_STATE_CHANGED);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(systemReceiver, filter, Context.RECEIVER_EXPORTED);
        } else {
            registerReceiver(systemReceiver, filter);
        }
    }

    private void unregisterSystemReceivers() {
        if (systemReceiver != null) {
            try { unregisterReceiver(systemReceiver); } catch (Exception ignored) {}
            systemReceiver = null;
        }
        lastLowBatteryThreshold = 100;
        lastCallState = TelephonyManager.EXTRA_STATE_IDLE;
    }

    private boolean isScreenOn() {
        PowerManager pm = (PowerManager) getSystemService(Context.POWER_SERVICE);
        return pm != null && pm.isInteractive();
    }

    public void emitScreenState() {
        emitScreenState(isScreenOn(), false);
    }

    /** Answers an explicit Mac request even when forwarding is currently idle. */
    public void emitCurrentScreenState() {
        boolean on = isScreenOn();
        emitScreenState(on, true);
        Log.i(TAG, "Reported requested screen state: " + on);
    }

    private void emitScreenState(boolean on, boolean force) {
        if (!force && !forwardingEnabled) return;
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("on", on);
        emitFrame(MSG_SCREEN, m);
    }

    private void handleBatteryIntent(Intent intent) {
        int level = intent.getIntExtra(BatteryManager.EXTRA_LEVEL, -1);
        int scale = intent.getIntExtra(BatteryManager.EXTRA_SCALE, 100);
        int status = intent.getIntExtra(BatteryManager.EXTRA_STATUS, -1);
        boolean charging = status == BatteryManager.BATTERY_STATUS_CHARGING
                || status == BatteryManager.BATTERY_STATUS_FULL;
        if (level < 0 || scale <= 0) return;
        int pct = (level * 100) / scale;
        if (charging || pct > 20) {
            lastLowBatteryThreshold = 100;
            return;
        }
        if (!forwardingEnabled) return;
        if (pct <= 5 && lastLowBatteryThreshold > 5) {
            lastLowBatteryThreshold = 5;
            emitBatteryAlert(pct, false);
        } else if (pct <= 15 && lastLowBatteryThreshold > 15) {
            lastLowBatteryThreshold = 15;
            emitBatteryAlert(pct, false);
        }
    }

    private void emitBatteryAlert(int pct, boolean charging) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("pct", pct);
        m.put("charging", charging);
        emitFrame(MSG_BATTERY, m);
    }

    private void handlePhoneStateIntent(Intent intent) {
        String state = intent.getStringExtra(TelephonyManager.EXTRA_STATE);
        if (state == null || state.equals(lastCallState)) return;
        lastCallState = state;
        if (!forwardingEnabled) return;

        String mapped;
        if (TelephonyManager.EXTRA_STATE_RINGING.equals(state)) mapped = "ringing";
        else if (TelephonyManager.EXTRA_STATE_OFFHOOK.equals(state)) mapped = "active";
        else mapped = "ended";

        final String number = NotificationMeta.safeStr(intent.getStringExtra(TelephonyManager.EXTRA_INCOMING_NUMBER));
        worker.execute(() -> {
            if (!forwardingEnabled) return;
            String callerName = number.isEmpty() ? "Incoming Call" : assets.contactName(number);
            String contactHash = !number.isEmpty() ? assets.prepareContactPhotoByLookup(callerName, number) : null;

            Map<String, Object> m = new LinkedHashMap<>();
            m.put("state", mapped);
            m.put("name", callerName);
            if (!number.isEmpty()) m.put("number", number);
            if (contactHash != null) {
                m.put("cp", true);
                m.put("ch", contactHash);
            }
            emitFrame(MSG_CALL, m);
        });
    }

    private void handleCallNotification(StatusBarNotification sbn) {
        Bundle extras = sbn.getNotification().extras != null ? sbn.getNotification().extras : Bundle.EMPTY;
        String caller = NotificationMeta.safeStr(extras.getCharSequence(Notification.EXTRA_TITLE));
        if (caller.isEmpty()) return;
        final StatusBarNotification ref = sbn;
        worker.execute(() -> {
            String contactHash = assets.prepareContactPhotoHash(extras, ref.getKey(), caller);
            Map<String, Object> m = new LinkedHashMap<>();
            m.put("state", TelephonyManager.EXTRA_STATE_RINGING.equals(lastCallState) ? "ringing" : "active");
            m.put("name", NotificationMeta.clamp(caller, 80));
            m.put("nk", ref.getKey());
            if (contactHash != null) {
                m.put("cp", true);
                m.put("ch", contactHash);
            }
            emitFrame(MSG_CALL, m);
        });
    }

    // MARK: - Media Session Controls

    private void setupMediaSessionListener() {
        if (mediaListenerRegistered) return;
        try {
            mediaSessionManager = (MediaSessionManager) getSystemService(Context.MEDIA_SESSION_SERVICE);
            if (mediaSessionManager == null) return;
            ComponentName cn = new ComponentName(this, NotificationForwarder.class);
            mediaSessionManager.addOnActiveSessionsChangedListener(sessionsListener, cn, handler);
            mediaListenerRegistered = true;
            bindPrimaryMediaController(mediaSessionManager.getActiveSessions(cn));
        } catch (Throwable t) {
            Log.w(TAG, "MediaSession setup skipped", t);
        }
    }

    private void teardownMediaSessionListener() {
        mediaListenerRegistered = false;
        if (activeMediaController != null) {
            try { activeMediaController.unregisterCallback(mediaCallback); } catch (Exception ignored) {}
            activeMediaController = null;
        }
        if (mediaSessionManager != null) {
            try { mediaSessionManager.removeOnActiveSessionsChangedListener(sessionsListener); } catch (Exception ignored) {}
        }
        lastMediaArtKey = "";
        lastMediaArtHash = null;
        lastEmittedMediaSig = "";
    }

    private void bindPrimaryMediaController(List<MediaController> controllers) {
        if (activeMediaController != null) {
            try { activeMediaController.unregisterCallback(mediaCallback); } catch (Exception ignored) {}
            activeMediaController = null;
        }
        // Drop our own sessions: MacMediaNotifier's fake session mirrors Mac
        // playback — forwarding it would echo Mac media back to the Mac.
        List<MediaController> external = new ArrayList<>();
        if (controllers != null) {
            for (MediaController mc : controllers) {
                if (!getPackageName().equals(mc.getPackageName())) external.add(mc);
            }
        }
        if (external.isEmpty()) {
            emitClearedMediaState();
            return;
        }
        controllers = external;
        MediaController picked = controllers.get(0);
        for (MediaController mc : controllers) {
            PlaybackState ps = mc.getPlaybackState();
            if (ps != null && ps.getState() == PlaybackState.STATE_PLAYING) {
                picked = mc;
                break;
            }
        }
        activeMediaController = picked;
        activeMediaController.registerCallback(mediaCallback, handler);
        emitCurrentMediaState();
    }

    private void emitClearedMediaState() {
        worker.execute(this::emitClearedMediaStateOnWorker);
    }

    private void emitClearedMediaStateOnWorker() {
        lastMediaArtKey = "";
        lastMediaArtHash = null;
        if (!forwardingEnabled) {
            lastEmittedMediaSig = "";
            return;
        }
        if (lastEmittedMediaSig.isEmpty() || CLEARED_MEDIA_SIG.equals(lastEmittedMediaSig)) {
            lastEmittedMediaSig = CLEARED_MEDIA_SIG;
            return;
        }
        lastEmittedMediaSig = CLEARED_MEDIA_SIG;
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("track", "");
        m.put("artist", "");
        m.put("playing", false);
        emitFrame(MSG_MEDIA, m);
    }

    public void emitCurrentMediaState() {
        if (!forwardingEnabled) return;
        final MediaController mc = activeMediaController;
        if (mc == null) {
            emitClearedMediaState();
            return;
        }
        worker.execute(() -> {
            try {
                MediaMetadata meta = mc.getMetadata();
                PlaybackState ps = mc.getPlaybackState();
                int pbState = ps != null ? ps.getState() : PlaybackState.STATE_NONE;
                if (meta == null || pbState == PlaybackState.STATE_NONE || pbState == PlaybackState.STATE_STOPPED) {
                    emitClearedMediaStateOnWorker();
                    return;
                }
                String track = NotificationMeta.safeStr(meta.getString(MediaMetadata.METADATA_KEY_TITLE));
                String artist = NotificationMeta.safeStr(meta.getString(MediaMetadata.METADATA_KEY_ARTIST));
                if (track.isEmpty() && artist.isEmpty()) {
                    emitClearedMediaStateOnWorker();
                    return;
                }
                long durMs = meta.getLong(MediaMetadata.METADATA_KEY_DURATION);
                long posMs = ps != null ? ps.getPosition() : 0L;
                boolean playing = ps != null && ps.getState() == PlaybackState.STATE_PLAYING;

                String pkg = mc.getPackageName();
                String artKey = pkg + "|" + track + "|" + artist;
                if (!artKey.equals(lastMediaArtKey)) {
                    lastMediaArtKey = artKey;
                    lastMediaArtHash = null;
                }

                String artHash = lastMediaArtHash;
                if (artHash == null) {
                    artHash = assets.prepareAlbumArtHash(meta, pkg, track, artist);
                    lastMediaArtHash = artHash;
                }

                int posSec = Math.max(0, (int) (posMs / 1000L));
                int durSec = Math.max(0, (int) (durMs / 1000L));
                String sig = artKey + "|" + playing + "|" + posSec + "|" + durSec + "|" + (artHash != null ? artHash : "");
                if (sig.equals(lastEmittedMediaSig)) return;
                lastEmittedMediaSig = sig;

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
                emitFrame(MSG_MEDIA, m);
            } catch (Throwable t) {
                Log.w(TAG, "Error emitting media state", t);
            }
        });
    }

    // MARK: - Helpers

    private boolean isBlockedByDnd(Notification n) {
        try {
            NotificationManager nm = (NotificationManager) getSystemService(Context.NOTIFICATION_SERVICE);
            if (nm == null) return false;
            int filter = nm.getCurrentInterruptionFilter();
            if (filter == NotificationManager.INTERRUPTION_FILTER_NONE
                    || filter == NotificationManager.INTERRUPTION_FILTER_ALARMS) {
                return true;
            }
            if (filter == NotificationManager.INTERRUPTION_FILTER_PRIORITY) {
                return n.priority < Notification.PRIORITY_HIGH
                        && !Notification.CATEGORY_MESSAGE.equals(n.category)
                        && !Notification.CATEGORY_CALL.equals(n.category);
            }
        } catch (Throwable ignored) {}
        return false;
    }

    public int getCurrentDndFilter() {
        try {
            NotificationManager nm = (NotificationManager) getSystemService(Context.NOTIFICATION_SERVICE);
            return nm != null ? nm.getCurrentInterruptionFilter() : NotificationManager.INTERRUPTION_FILTER_ALL;
        } catch (Throwable t) {
            return NotificationManager.INTERRUPTION_FILTER_ALL;
        }
    }

    private void emitFrame(byte msgType, Object payload) {
        AdbPortService svc = AdbPortService.getInstance();
        if (svc == null) return;
        byte[] frame = CborCodec.encodeFrame(msgType, payload);
        svc.sendNotifFrameToMac(frame);
    }

    private boolean isLowImportance(StatusBarNotification sbn, Notification n) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            try {
                RankingMap rm = getCurrentRanking();
                if (rm != null) {
                    Ranking ranking = new Ranking();
                    if (rm.getRanking(sbn.getKey(), ranking)) {
                        return ranking.getImportance() <= NotificationManager.IMPORTANCE_LOW;
                    }
                }
            } catch (Throwable ignored) {}
        }
        return n.priority <= Notification.PRIORITY_MIN;
    }

}
