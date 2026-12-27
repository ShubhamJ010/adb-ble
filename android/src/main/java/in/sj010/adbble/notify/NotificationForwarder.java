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

    final Handler handler = new Handler(Looper.getMainLooper());
    final ExecutorService worker = IdlePool.fixed(1);
    private final MediaSessionRelay media = new MediaSessionRelay(this);
    final NotifAssets assets = new NotifAssets(
            this, this::getActiveNotifications, media::controller);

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

    private volatile boolean screenGateEnabled = true;
    private volatile boolean dndSyncEnabled = true;
    volatile boolean forwardingEnabled = false;
    private volatile int lastLowBatteryThreshold = 100;
    private volatile String lastCallState = TelephonyManager.EXTRA_STATE_IDLE;
    private volatile boolean listenerConnected = false;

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
        sInstance = this;
        Log.i(TAG, "NotificationForwarder created");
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

    private boolean isVisibleNotification(StatusBarNotification sbn, RankingMap rm, Ranking ranking, String ownPkg) {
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
                if (isVisibleNotification(sbn, rm, ranking, ownPkg)) {
                    count++;
                }
            }
            return count;
        } catch (Throwable t) {
            Log.w(TAG, "Could not count visible notifications", t);
            return 0;
        }
    }

    /**
     * On-demand snapshot of currently visible active notifications for apps NOT
     * already covered by pinned/top forwarding. Read-only: no banners, no images,
     * no reply/mark-read metadata.
     */
    public byte[] snapshotNonAllowedActiveCbor(UsageTracker tracker) {
        List<Map<String, Object>> out = new ArrayList<>();
        if (!listenerConnected) return CborCodec.encode(out);
        try {
            StatusBarNotification[] active = getActiveNotifications();
            if (active == null || active.length == 0) return CborCodec.encode(out);
            RankingMap rm = getCurrentRanking();
            Ranking ranking = new Ranking();
            String ownPkg = getPackageName();
            List<StatusBarNotification> filtered = new ArrayList<>();
            for (StatusBarNotification sbn : active) {
                if (!isVisibleNotification(sbn, rm, ranking, ownPkg)) continue;
                String pkg = sbn.getPackageName();
                if (tracker != null && tracker.isAppAllowed(pkg)) continue;
                filtered.add(sbn);
            }
            filtered.sort((a, b) -> Long.compare(b.getPostTime(), a.getPostTime()));
            android.content.pm.PackageManager pm = getPackageManager();
            int limit = Math.min(40, filtered.size());
            for (int i = 0; i < limit; i++) {
                StatusBarNotification sbn = filtered.get(i);
                Notification n = sbn.getNotification();
                Bundle extras = n.extras != null ? n.extras : Bundle.EMPTY;
                String pkg = sbn.getPackageName();
                String appLabel = pkg;
                try {
                    CharSequence cs = pm.getApplicationLabel(pm.getApplicationInfo(pkg, 0));
                    if (cs != null && cs.length() > 0) appLabel = cs.toString();
                } catch (Throwable ignored) {}
                String title = NotificationMeta.clamp(
                        NotificationMeta.safeStr(extras.getCharSequence(Notification.EXTRA_TITLE)), 120);
                CharSequence bigText = extras.getCharSequence(Notification.EXTRA_BIG_TEXT);
                CharSequence rawText = bigText != null ? bigText : extras.getCharSequence(Notification.EXTRA_TEXT);
                String body = NotificationMeta.clamp(NotificationMeta.safeStr(rawText), 600);
                String sender = NotificationMeta.extractSenderName(extras, title);
                Map<String, Object> m = new LinkedHashMap<>();
                m.put("nk", sbn.getKey());
                m.put("pkg", pkg);
                m.put("h", CborCodec.appHash16(pkg));
                m.put("app", NotificationMeta.clamp(appLabel, 48));
                m.put("t", title);
                m.put("b", body);
                m.put("ts", sbn.getPostTime() / 1000L);
                if (!sender.isEmpty()) m.put("sn", NotificationMeta.clamp(sender, 64));
                out.add(m);
            }
        } catch (Throwable t) {
            Log.w(TAG, "Could not snapshot non-allowed active notifications", t);
        }
        return CborCodec.encode(out);
    }

    public void setForwardingEnabled(boolean enabled) {
        this.forwardingEnabled = enabled;
        handler.post(() -> {
            if (forwardingEnabled && listenerConnected) {
                registerSystemReceivers();
                media.setEnabled(true);
                emitScreenState();
            } else {
                media.setEnabled(false);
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
                    if (rm != null && rm.getRanking(sbn.getKey(), ranking)) {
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

        // Idle gate: no Mac and no forwarding means no capture, ranking,
        // stats persistence, or device-change wakeups on every notification.
        AdbBleService svc = AdbBleService.getInstance();
        if (svc == null || !svc.isMacConnected() || !forwardingEnabled) return;

        media.refreshFromNotification(sbn);

        boolean isCall = Notification.CATEGORY_CALL.equals(n.category);
        if (isSuppressedPost(sbn, n, isCall)) return;

        String pkg = sbn.getPackageName();
        UsageTracker tracker = svc.getUsageTracker();
        recordPosted(sbn, n, pkg, tracker, isCall);
        notifyDeviceChange();

        // Special handling: incoming call notification gives us reliable caller name
        if (isCall) {
            handleCallNotification(sbn);
            return;
        }

        if (isForwardingBlocked(tracker, pkg, n)) return;

        routePostedNotification(sbn, n, pkg, svc, tracker);
    }

    private boolean isSuppressedPost(StatusBarNotification sbn, Notification n, boolean isCall) {
        // Ignore ongoing silent/progress-only foreground service banners except calls
        if (!isCall && (sbn.isOngoing() || (n.flags & Notification.FLAG_GROUP_SUMMARY) != 0)) {
            return true;
        }
        if (!isCall && NotificationMeta.isNoisyCategory(n)) {
            return true;
        }

        if (!isCall && isLowImportance(sbn, n)) {
            return true;
        }
        return false;
    }

    private void recordPosted(StatusBarNotification sbn, Notification n, String pkg, UsageTracker tracker, boolean isCall) {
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
    }

    private boolean isForwardingBlocked(UsageTracker tracker, String pkg, Notification n) {
        if (tracker == null) return true;
        tracker.refreshIfStale();
        if (!tracker.isAppAllowed(pkg)) return true;

        if (screenGateEnabled && isScreenOn()) {
            return true;
        }

        if (dndSyncEnabled && isBlockedByDnd(n)) {
            return true;
        }
        return false;
    }

    private void routePostedNotification(StatusBarNotification sbn, Notification n, String pkg, AdbBleService svc, UsageTracker tracker) {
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
            activeNotifs.put(key, new ActiveNotifRecord(pkg, bodyHash, replyAction, markReadAction, n.contentIntent));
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
        activeNotifs.put(key, new ActiveNotifRecord(pkg, bodyHash, replyAction, markReadAction, n.contentIntent));

        // Build full CBOR payload off main binder path if images/contacts need extraction
        final StatusBarNotification sbnRef = sbn;
        worker.execute(() -> buildAndQueueNotification(sbnRef, svc, tracker));
    }

    private void buildAndQueueNotification(StatusBarNotification sbn, AdbBleService svc, UsageTracker tracker) {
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
        AdbBleService svc = AdbBleService.getInstance();
        // Idle gate: no Mac or no forwarding means no stats, prefs writes,
        // device-change wakeups, or frames on notification removals. Still drop
        // the removed key so reconnect starts with a clean cache.
        if (svc == null || !svc.isMacConnected() || !forwardingEnabled) {
            activeNotifs.remove(key);
            seenNotifPkgs.remove(key);
            return;
        }
        boolean had = activeNotifs.remove(key) != null;
        String cachedPkg = seenNotifPkgs.remove(key);
        String pkg = sbn.getPackageName() != null ? sbn.getPackageName() : cachedPkg;
        notifyDeviceChange();

        if (pkg != null) {
            if (reason == REASON_CLICK) {
                recordInteractionAndMaybePush(svc, pkg, 5);
            } else if (reason == REASON_CANCEL || reason == REASON_CANCEL_ALL) {
                UsageTracker tracker = svc.getUsageTracker();
                if (tracker != null && tracker.recordDismiss(pkg, 1)) {
                    svc.broadcastNotifConfigIfSubscribed();
                }
            }
        }

        // VoIP calls (WhatsApp etc.) never fire telephony broadcasts, so
        // their call notification disappearing IS the call ending. The
        // default dialer's notification is excluded: telephony owns PSTN
        // lifecycle and its removal at answer would kill a live call UI.
        Notification removedNotif = sbn.getNotification();
        if (forwardingEnabled && removedNotif != null
                && Notification.CATEGORY_CALL.equals(removedNotif.category)
                && !isDefaultDialerPackage(sbn.getPackageName())) {
            Map<String, Object> m = new LinkedHashMap<>();
            m.put("state", "ended");
            m.put("nk", key);
            emitFrame(MSG_CALL, m);
        }

        if (had && forwardingEnabled) {
            Map<String, Object> m = new LinkedHashMap<>();
            m.put("nk", key);
            emitFrame(MSG_REMOVED, m);
        }

        media.handleTransportRemoved(sbn);
    }

    // MARK: - Actions from Mac (Reply / Dismiss / Mark Read / Call / Media)

    public void handleCommandFromMac(byte opcode, Map<String, Object> payload) {
        switch (opcode) {
            case 0x02: { // Dismiss notification
                String nk = NotificationMeta.strVal(payload, "nk");
                if (nk != null) {
                    ActiveNotifRecord rec = activeNotifs.remove(nk);
                    String pkg = rec != null ? rec.pkg : seenNotifPkgs.remove(nk);
                    AdbBleService svc = AdbBleService.getInstance();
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
                media.execute(NotificationMeta.strVal(payload, "cmd"));
                break;
            }
            case 0x1C: { // Tap notification on the phone (banner click on Mac)
                String nk = NotificationMeta.strVal(payload, "nk");
                if (nk != null) {
                    executeOpenNotification(nk);
                }
                break;
            }
            default:
                break;
        }
    }

    public boolean pauseMedia() {
        return media.pause();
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
            recordInteractionAndMaybePush(AdbBleService.getInstance(), rec.pkg, 6);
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
                recordInteractionAndMaybePush(AdbBleService.getInstance(), pkg, 4);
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
            recordInteractionAndMaybePush(AdbBleService.getInstance(), pkg, 4);
        }
    }

    private void recordInteractionAndMaybePush(AdbBleService svc, String pkg, int weight) {
        if (svc == null || pkg == null) return;
        UsageTracker tracker = svc.getUsageTracker();
        if (tracker == null) return;
        if (tracker.recordInteraction(pkg, weight)) {
            svc.broadcastNotifConfigIfSubscribed();
        }
    }

    private boolean isDefaultDialerPackage(String pkg) {
        if (pkg == null) return false;
        try {
            TelecomManager tm = (TelecomManager) getSystemService(Context.TELECOM_SERVICE);
            return tm != null && pkg.equals(tm.getDefaultDialerPackage());
        } catch (Throwable t) {
            return false;
        }
    }

    // Simulate the user tapping the notification in the shade: fire its
    // content intent (opens the app/chat, e.g. a WhatsApp conversation),
    // then cancel it like a real tap dismisses it with autoCancel. The
    // Mac opens the same app in single-app mirror right after, moving
    // the just-opened task to the virtual display. No interaction stat:
    // the foreground open is credited by UsageTracker itself.
    private void executeOpenNotification(String notifKey) {
        ActiveNotifRecord rec = activeNotifs.get(notifKey);
        if (rec == null || rec.contentIntent == null) return;
        try {
            rec.contentIntent.send(this, 0, null);
            Log.i(TAG, "Fired notification content intent for key=" + notifKey);
        } catch (Throwable t) {
            Log.w(TAG, "Content intent send failed", t);
            return;
        }
        try { cancelNotification(notifKey); } catch (Throwable t) { Log.w(TAG, "cancelNotification failed", t); }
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
            emitBatteryAlert(pct);
        } else if (pct <= 15 && lastLowBatteryThreshold > 15) {
            lastLowBatteryThreshold = 15;
            emitBatteryAlert(pct);
        }
    }

    private void emitBatteryAlert(int pct) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("pct", pct);
        m.put("charging", false);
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

        final String rawNumber = NotificationMeta.safeStr(intent.getStringExtra(TelephonyManager.EXTRA_INCOMING_NUMBER));
        worker.execute(() -> {
            if (!forwardingEnabled) return;
            String number = rawNumber;
            if (number.isEmpty() && "active".equals(mapped)) {
                number = assets.lastOutgoingNumber();
            }
            String callerName = number.isEmpty() ? "" : assets.contactName(number);
            String contactHash = !number.isEmpty() ? assets.prepareContactPhotoByLookup(callerName, number) : null;

            Map<String, Object> m = new LinkedHashMap<>();
            m.put("state", mapped);
            if (!callerName.isEmpty()) m.put("name", callerName);
            if (!number.isEmpty()) m.put("number", number);
            if (contactHash != null) {
                m.put("cp", true);
                m.put("ch", contactHash);
            }
            emitFrame(MSG_CALL, m);
        });
    }

    private void handleCallNotification(StatusBarNotification sbn) {
        Notification notif = sbn.getNotification();
        Bundle extras = notif != null && notif.extras != null ? notif.extras : Bundle.EMPTY;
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

    void emitFrame(byte msgType, Object payload) {
        AdbBleService svc = AdbBleService.getInstance();
        if (svc == null) return;
        byte[] frame = CborCodec.encodeFrame(msgType, payload);
        svc.sendNotifFrameToMac(frame);
    }

    private boolean isLowImportance(StatusBarNotification sbn, Notification n) {
        try {
            RankingMap rm = getCurrentRanking();
            if (rm != null) {
                Ranking ranking = new Ranking();
                if (rm.getRanking(sbn.getKey(), ranking)) {
                    return ranking.getImportance() <= NotificationManager.IMPORTANCE_LOW;
                }
            }
        } catch (RuntimeException e) {
            Log.w(TAG, "Ranking lookup failed, fell back to priority", e);
        }
        return n.priority <= Notification.PRIORITY_MIN;
    }

    private void notifyDeviceChange() {
        AdbBleService svc = AdbBleService.getInstance();
        if (svc != null && svc.isMacConnected()) svc.onDeviceNotificationsChanged();
    }

}
