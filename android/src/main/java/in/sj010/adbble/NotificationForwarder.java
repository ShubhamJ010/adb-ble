package in.sj010.adbble;

import android.app.Notification;
import android.app.NotificationManager;
import android.app.Person;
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
import android.os.Parcelable;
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
import java.util.concurrent.Executors;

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
    private static final int ACTIVE_NOTIF_MAX = 64;

    private static volatile NotificationForwarder sInstance;

    private final Handler handler = new Handler(Looper.getMainLooper());
    private final ExecutorService worker = Executors.newSingleThreadExecutor();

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
    };
    private final MediaSessionManager.OnActiveSessionsChangedListener sessionsListener = controllers -> {
        bindPrimaryMediaController(controllers);
    };

    private volatile boolean screenGateEnabled = true;
    private volatile boolean dndSyncEnabled = true;
    private volatile boolean forwardingEnabled = false;
    private volatile int lastLowBatteryThreshold = 100;
    private volatile String lastCallState = TelephonyManager.EXTRA_STATE_IDLE;
    private volatile boolean listenerConnected = false;
    private volatile String lastMediaArtKey = "";
    private volatile String lastMediaArtHash = null;
    private volatile String lastEmittedMediaSig = "";

    private static final class ActiveNotifRecord {
        final StatusBarNotification sbn;
        String lastBodyHash;

        ActiveNotifRecord(StatusBarNotification sbn, String lastBodyHash) {
            this.sbn = sbn;
            this.lastBodyHash = lastBodyHash;
        }
    }

    public static NotificationForwarder getInstance() {
        return sInstance;
    }

    @Override
    public void onCreate() {
        super.onCreate();
        sInstance = this;
        registerSystemReceivers();
        Log.i(TAG, "NotificationForwarder created");
    }

    @Override
    public void onListenerConnected() {
        super.onListenerConnected();
        listenerConnected = true;
        Log.i(TAG, "NotificationListenerService connected");
        setupMediaSessionListener();
        emitScreenState();
        AdbPortService svc = AdbPortService.getInstance();
        if (svc != null) {
            svc.onNotifListenerStateChanged(true);
        }
    }

    @Override
    public void onListenerDisconnected() {
        listenerConnected = false;
        teardownMediaSessionListener();
        Log.i(TAG, "NotificationListenerService disconnected");
        super.onListenerDisconnected();
    }

    @Override
    public void onDestroy() {
        sInstance = null;
        listenerConnected = false;
        handler.removeCallbacksAndMessages(null);
        teardownMediaSessionListener();
        if (systemReceiver != null) {
            try { unregisterReceiver(systemReceiver); } catch (Exception ignored) {}
            systemReceiver = null;
        }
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
            return true;
        } catch (RuntimeException e) {
            Log.e(TAG, "Failed to clear active notifications", e);
            return false;
        }
    }

    public void setForwardingEnabled(boolean enabled) {
        this.forwardingEnabled = enabled;
        if (enabled) {
            emitScreenState();
            emitCurrentMediaState();
        }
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
                    if (n == null || isNoisyCategory(n)) continue;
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
        if (!isCall && isNoisyCategory(n)) {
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
                    || findReplyAction(n) != null;
            tracker.recordNotifPosted(pkg, interactiveType, isNewPost);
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
        String title = safeStr(extras.getCharSequence(Notification.EXTRA_TITLE));
        CharSequence bigText = extras.getCharSequence(Notification.EXTRA_BIG_TEXT);
        CharSequence text = bigText != null ? bigText : extras.getCharSequence(Notification.EXTRA_TEXT);
        String body = safeStr(text);
        if (title.isEmpty() && body.isEmpty()) return;

        String key = sbn.getKey();
        String bodyHash = sha1Short(title + "\n" + body);

        // Delta update check for existing notification key
        ActiveNotifRecord prev = activeNotifs.get(key);
        if (prev != null) {
            if (bodyHash.equals(prev.lastBodyHash)) {
                return;
            }
            prev.lastBodyHash = bodyHash;
            activeNotifs.put(key, new ActiveNotifRecord(sbn, bodyHash));
            Map<String, Object> delta = new LinkedHashMap<>();
            delta.put("nk", key);
            delta.put("t", clamp(title, 120));
            delta.put("b", clamp(body, 600));
            emitFrame(MSG_DELTA, delta);
            return;
        }

        // Dedup ring check (pkg + title + body within 30s)
        String dedupKey = sha1Short(pkg + "|" + title + "|" + body);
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
        activeNotifs.put(key, new ActiveNotifRecord(sbn, bodyHash));

        // Build full CBOR payload off main binder path if images/contacts need extraction
        final StatusBarNotification sbnRef = sbn;
        worker.execute(() -> buildAndQueueNotification(sbnRef, svc, tracker));
    }

    private void buildAndQueueNotification(StatusBarNotification sbn, AdbPortService svc, UsageTracker tracker) {
        Notification n = sbn.getNotification();
        Bundle extras = n.extras != null ? n.extras : Bundle.EMPTY;
        String pkg = sbn.getPackageName();
        UsageTracker.AppEntry appEntry = tracker.resolveEntry(pkg);

        String title = clamp(safeStr(extras.getCharSequence(Notification.EXTRA_TITLE)), 120);
        CharSequence bigText = extras.getCharSequence(Notification.EXTRA_BIG_TEXT);
        CharSequence rawText = bigText != null ? bigText : extras.getCharSequence(Notification.EXTRA_TEXT);
        String body = clamp(safeStr(rawText), 600);

        String senderName = extractSenderName(extras, title);
        String contactHash = extractAndCacheContactPhoto(extras, senderName);
        String imgKey = extractAndCacheNotifImage(extras, sbn.getKey());

        boolean hasRemoteInput = findReplyAction(n) != null;
        boolean hasMarkRead = findMarkReadAction(n) != null;

        int prio = mapPriority(n);
        String cat = mapCategory(n);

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
        if (!senderName.isEmpty()) m.put("sn", clamp(senderName, 64));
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
            if (reason == REASON_CLICK) {
                recordInteractionAndMaybePush(svc, pkg, 5);
            } else if ((reason == REASON_CANCEL || reason == REASON_CANCEL_ALL)
                    && svc != null && svc.getUsageTracker() != null) {
                if (svc.getUsageTracker().recordDismiss(pkg, 1)) {
                    svc.broadcastNotifConfigIfSubscribed();
                }
            }
        }

        if (had && forwardingEnabled) {
            Map<String, Object> m = new LinkedHashMap<>();
            m.put("nk", key);
            emitFrame(MSG_REMOVED, m);
        }
    }

    // MARK: - Actions from Mac (Reply / Dismiss / Mark Read / Call / Media)

    public void handleCommandFromMac(byte opcode, Map<String, Object> payload) {
        switch (opcode) {
            case 0x02: { // Dismiss notification
                String nk = strVal(payload, "nk");
                if (nk != null) {
                    ActiveNotifRecord rec = activeNotifs.remove(nk);
                    String pkg = rec != null ? rec.sbn.getPackageName() : seenNotifPkgs.remove(nk);
                    AdbPortService svc = AdbPortService.getInstance();
                    if (pkg != null && svc != null && svc.getUsageTracker() != null) {
                        svc.getUsageTracker().recordDismiss(pkg, 1);
                    }
                    try { cancelNotification(nk); } catch (Throwable t) { Log.w(TAG, "cancelNotification failed", t); }
                }
                break;
            }
            case 0x10: { // Inline reply via RemoteInput
                String nk = strVal(payload, "nk");
                String replyText = strVal(payload, "text");
                if (nk != null && replyText != null && !replyText.isEmpty()) {
                    executeInlineReply(nk, replyText);
                }
                break;
            }
            case 0x11: { // Mark as read
                String nk = strVal(payload, "nk");
                if (nk != null) {
                    executeMarkRead(nk);
                }
                break;
            }
            case 0x12: { // Call answer / reject
                String action = strVal(payload, "action");
                executeCallAction(action);
                break;
            }
            case 0x13: { // Media transport control
                String cmd = strVal(payload, "cmd");
                executeMediaCommand(cmd);
                break;
            }
            default:
                break;
        }
    }

    private void executeInlineReply(String notifKey, String replyText) {
        ActiveNotifRecord rec = activeNotifs.get(notifKey);
        if (rec == null || rec.sbn.getNotification() == null) return;
        Notification.Action action = findReplyAction(rec.sbn.getNotification());
        if (action == null || action.actionIntent == null) return;
        RemoteInput[] inputs = action.getRemoteInputs();
        if (inputs == null || inputs.length == 0) return;

        try {
            Intent fill = new Intent();
            Bundle results = new Bundle();
            for (RemoteInput ri : inputs) {
                results.putCharSequence(ri.getResultKey(), replyText);
            }
            RemoteInput.addResultsToIntent(inputs, fill, results);
            action.actionIntent.send(this, 0, fill);
            recordInteractionAndMaybePush(AdbPortService.getInstance(), rec.sbn.getPackageName(), 6);
            Log.i(TAG, "Sent inline reply via RemoteInput for key=" + notifKey);
        } catch (Throwable t) {
            Log.w(TAG, "Failed sending RemoteInput reply", t);
        }
    }

    private void executeMarkRead(String notifKey) {
        ActiveNotifRecord rec = activeNotifs.get(notifKey);
        String pkg = rec != null ? rec.sbn.getPackageName() : seenNotifPkgs.get(notifKey);
        if (rec != null && rec.sbn.getNotification() != null) {
            Notification.Action readAction = findMarkReadAction(rec.sbn.getNotification());
            if (readAction != null && readAction.actionIntent != null) {
                try {
                    readAction.actionIntent.send(this, 0, null);
                    activeNotifs.remove(notifKey);
                    recordInteractionAndMaybePush(AdbPortService.getInstance(), pkg, 4);
                    Log.i(TAG, "Fired mark-read action for key=" + notifKey);
                    return;
                } catch (Throwable t) {
                    Log.w(TAG, "Mark-read action send failed", t);
                }
            }
        }
        try {
            activeNotifs.remove(notifKey);
            if (pkg != null) {
                recordInteractionAndMaybePush(AdbPortService.getInstance(), pkg, 4);
            }
            cancelNotification(notifKey);
        } catch (Throwable ignored) {}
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
        systemReceiver = new BroadcastReceiver() {
            @Override
            public void onReceive(Context context, Intent intent) {
                if (intent == null || intent.getAction() == null) return;
                String act = intent.getAction();
                if (Intent.ACTION_SCREEN_ON.equals(act)) {
                    emitScreenState(true);
                } else if (Intent.ACTION_SCREEN_OFF.equals(act)) {
                    emitScreenState(false);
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

    private boolean isScreenOn() {
        PowerManager pm = (PowerManager) getSystemService(Context.POWER_SERVICE);
        return pm != null && pm.isInteractive();
    }

    public void emitScreenState() {
        emitScreenState(isScreenOn());
    }

    public void emitCurrentScreenState() {
        boolean on = isScreenOn();
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("on", on);
        emitFrame(MSG_SCREEN, m);
        Log.i(TAG, "Reported requested screen state: " + on);
    }

    private void emitScreenState(boolean on) {
        if (!forwardingEnabled) return;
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

        String number = safeStr(intent.getStringExtra(TelephonyManager.EXTRA_INCOMING_NUMBER));
        String callerName = number.isEmpty() ? "Incoming Call" : lookupContactNameByNumber(number);
        String contactHash = !number.isEmpty() ? cacheContactPhotoByLookup(callerName, number) : null;

        Map<String, Object> m = new LinkedHashMap<>();
        m.put("state", mapped);
        m.put("name", callerName);
        if (!number.isEmpty()) m.put("number", number);
        if (contactHash != null) {
            m.put("cp", true);
            m.put("ch", contactHash);
        }
        emitFrame(MSG_CALL, m);
    }

    private void handleCallNotification(StatusBarNotification sbn) {
        Bundle extras = sbn.getNotification().extras != null ? sbn.getNotification().extras : Bundle.EMPTY;
        String caller = safeStr(extras.getCharSequence(Notification.EXTRA_TITLE));
        if (caller.isEmpty()) return;
        final StatusBarNotification ref = sbn;
        worker.execute(() -> {
            String contactHash = extractAndCacheContactPhoto(extras, caller);
            Map<String, Object> m = new LinkedHashMap<>();
            m.put("state", TelephonyManager.EXTRA_STATE_RINGING.equals(lastCallState) ? "ringing" : "active");
            m.put("name", clamp(caller, 80));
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
        try {
            mediaSessionManager = (MediaSessionManager) getSystemService(Context.MEDIA_SESSION_SERVICE);
            if (mediaSessionManager == null) return;
            ComponentName cn = new ComponentName(this, NotificationForwarder.class);
            mediaSessionManager.addOnActiveSessionsChangedListener(sessionsListener, cn, handler);
            bindPrimaryMediaController(mediaSessionManager.getActiveSessions(cn));
        } catch (Throwable t) {
            Log.w(TAG, "MediaSession setup skipped", t);
        }
    }

    private void teardownMediaSessionListener() {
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
        if (controllers == null || controllers.isEmpty()) return;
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

    public void emitCurrentMediaState() {
        if (!forwardingEnabled || activeMediaController == null) return;
        final MediaController mc = activeMediaController;
        worker.execute(() -> {
            try {
                MediaMetadata meta = mc.getMetadata();
                PlaybackState ps = mc.getPlaybackState();
                if (meta == null) return;
                String track = safeStr(meta.getString(MediaMetadata.METADATA_KEY_TITLE));
                String artist = safeStr(meta.getString(MediaMetadata.METADATA_KEY_ARTIST));
                if (track.isEmpty() && artist.isEmpty()) return;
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
                if (artHash == null || !new File(new File(getCacheDir(), "album_art"), artHash + ".jpg").exists()) {
                    artHash = extractAndCacheAlbumArt(meta, pkg, track, artist);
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
                m.put("track", clamp(track, 100));
                m.put("artist", clamp(artist, 80));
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

    private String extractAndCacheAlbumArt(MediaMetadata meta, String pkg, String track, String artist) {
        try {
            String artHash = sha1Short(pkg + ":" + track + ":" + artist);
            File dir = new File(getCacheDir(), "album_art");
            File out = new File(dir, artHash + ".jpg");
            if (out.exists()) return artHash;

            Bitmap bmp = null;
            if (meta != null) {
                // 1. Check direct bitmaps in MediaMetadata
                try {
                    bmp = meta.getBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART);
                    if (bmp == null) {
                        bmp = meta.getBitmap(MediaMetadata.METADATA_KEY_ART);
                    }
                } catch (Throwable ignored) {}

                // 2. Check URIs in MediaMetadata (subsampled to avoid decoding multi-MB bitmaps)
                if (bmp == null) {
                    String uriStr = meta.getString(MediaMetadata.METADATA_KEY_ALBUM_ART_URI);
                    if (uriStr == null || uriStr.isEmpty()) {
                        uriStr = meta.getString(MediaMetadata.METADATA_KEY_ART_URI);
                    }
                    if (uriStr != null && !uriStr.isEmpty()) {
                        bmp = decodeSampledUriBitmap(Uri.parse(uriStr), 160);
                    }
                }
            }

            // 3. Fallback: Check active notifications from the same package
            if (bmp == null && pkg != null && !pkg.isEmpty()) {
                try {
                    StatusBarNotification[] notifs = getActiveNotifications();
                    if (notifs != null) {
                        for (StatusBarNotification sbn : notifs) {
                            if (sbn != null && pkg.equals(sbn.getPackageName())) {
                                Notification n = sbn.getNotification();
                                if (n != null && n.extras != null) {
                                    Bundle extras = n.extras;
                                    Object pic = extras.get(Notification.EXTRA_PICTURE);
                                    if (pic instanceof Bitmap) {
                                        bmp = (Bitmap) pic;
                                    } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                                        Object largeIcon = extras.get(Notification.EXTRA_LARGE_ICON_BIG);
                                        if (largeIcon == null) largeIcon = extras.get(Notification.EXTRA_LARGE_ICON);
                                        if (largeIcon instanceof Icon) {
                                            bmp = iconToBitmap((Icon) largeIcon);
                                        } else if (largeIcon instanceof Bitmap) {
                                            bmp = (Bitmap) largeIcon;
                                        }
                                    } else {
                                        Object largeIcon = extras.get(Notification.EXTRA_LARGE_ICON);
                                        if (largeIcon instanceof Bitmap) {
                                            bmp = (Bitmap) largeIcon;
                                        }
                                    }
                                    if (bmp != null) break;
                                }
                            }
                        }
                    }
                } catch (Throwable ignored) {}
            }

            if (bmp == null) return null;

            if (!dir.exists()) dir.mkdirs();
            Bitmap scaled = scaleBitmapMax(bmp, 160);
            try (FileOutputStream fos = new FileOutputStream(out)) {
                scaled.compress(Bitmap.CompressFormat.JPEG, 85, fos);
            }
            pruneDir(dir, 30);
            return artHash;
        } catch (Throwable t) {
            return null;
        }
    }

    private Bitmap decodeSampledUriBitmap(Uri uri, int targetDim) {
        try {
            BitmapFactory.Options opts = new BitmapFactory.Options();
            opts.inJustDecodeBounds = true;
            try (java.io.InputStream is = getContentResolver().openInputStream(uri)) {
                if (is == null) return null;
                BitmapFactory.decodeStream(is, null, opts);
            }
            int maxDim = Math.max(opts.outWidth, opts.outHeight);
            int sample = 1;
            while (maxDim / (sample * 2) >= targetDim) {
                sample *= 2;
            }
            BitmapFactory.Options decodeOpts = new BitmapFactory.Options();
            decodeOpts.inSampleSize = sample;
            try (java.io.InputStream is = getContentResolver().openInputStream(uri)) {
                return is != null ? BitmapFactory.decodeStream(is, null, decodeOpts) : null;
            }
        } catch (Throwable ignored) {
            return null;
        }
    }

    // MARK: - Media / Image / Contact Extraction

    private String extractAndCacheNotifImage(Bundle extras, String notifKey) {
        try {
            Bitmap bmp = null;
            Object pic = extras.get(Notification.EXTRA_PICTURE);
            if (pic instanceof Bitmap) {
                bmp = (Bitmap) pic;
            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                Object iconObj = extras.get(Notification.EXTRA_LARGE_ICON_BIG);
                if (iconObj instanceof Icon) bmp = iconToBitmap((Icon) iconObj);
                else if (iconObj instanceof Bitmap) bmp = (Bitmap) iconObj;
            }
            if (bmp == null) return null;
            String imgKey = sha1Short(notifKey + ":" + bmp.getWidth() + "x" + bmp.getHeight());
            File dir = new File(getCacheDir(), "notif_images");
            if (!dir.exists()) dir.mkdirs();
            File out = new File(dir, imgKey + ".png");
            if (!out.exists()) {
                Bitmap scaled = scaleBitmapMax(bmp, 640);
                try (FileOutputStream fos = new FileOutputStream(out)) {
                    scaled.compress(Bitmap.CompressFormat.PNG, 88, fos);
                }
                pruneDir(dir, 20);
            }
            return imgKey;
        } catch (Throwable t) {
            return null;
        }
    }

    private String extractAndCacheContactPhoto(Bundle extras, String senderName) {
        if (senderName == null || senderName.isEmpty()) return null;
        String senderHash = sha1Short(senderName);
        File dir = new File(getCacheDir(), "contact_photos");
        if (!dir.exists()) dir.mkdirs();
        File out = new File(dir, senderHash + ".png");
        if (out.exists()) return senderHash;

        try {
            Bitmap bmp = null;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                Parcelable[] msgs = extras.getParcelableArray(Notification.EXTRA_MESSAGES);
                if (msgs != null && msgs.length > 0 && msgs[msgs.length - 1] instanceof Bundle) {
                    Bundle last = (Bundle) msgs[msgs.length - 1];
                    Object personObj = last.getParcelable("sender_person");
                    if (personObj instanceof Person && ((Person) personObj).getIcon() != null) {
                        bmp = iconToBitmap(((Person) personObj).getIcon());
                    }
                }
            }
            if (bmp == null) {
                Object large = extras.get(Notification.EXTRA_LARGE_ICON);
                if (large instanceof Bitmap) bmp = (Bitmap) large;
                else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && large instanceof Icon) {
                    bmp = iconToBitmap((Icon) large);
                }
            }
            if (bmp != null) {
                Bitmap scaled = scaleBitmapMax(bmp, 128);
                try (FileOutputStream fos = new FileOutputStream(out)) {
                    scaled.compress(Bitmap.CompressFormat.PNG, 90, fos);
                }
                pruneDir(dir, 50);
                return senderHash;
            }
        } catch (Throwable ignored) {}
        return null;
    }

    private String cacheContactPhotoByLookup(String name, String number) {
        if (checkSelfPermission("android.permission.READ_CONTACTS") != PackageManager.PERMISSION_GRANTED) {
            return null;
        }
        String hash = sha1Short(name);
        File dir = new File(getCacheDir(), "contact_photos");
        if (!dir.exists()) dir.mkdirs();
        File out = new File(dir, hash + ".png");
        if (out.exists()) return hash;
        try {
            Uri uri = Uri.withAppendedPath(ContactsContract.PhoneLookup.CONTENT_FILTER_URI, Uri.encode(number));
            try (Cursor c = getContentResolver().query(uri, new String[]{ContactsContract.PhoneLookup.PHOTO_URI}, null, null, null)) {
                if (c != null && c.moveToFirst()) {
                    String photoUriStr = c.getString(0);
                    if (photoUriStr != null) {
                        try (java.io.InputStream is = getContentResolver().openInputStream(Uri.parse(photoUriStr))) {
                            if (is != null) {
                                Bitmap bmp = android.graphics.BitmapFactory.decodeStream(is);
                                if (bmp != null) {
                                    Bitmap scaled = scaleBitmapMax(bmp, 128);
                                    try (FileOutputStream fos = new FileOutputStream(out)) {
                                        scaled.compress(Bitmap.CompressFormat.PNG, 90, fos);
                                    }
                                    return hash;
                                }
                            }
                        }
                    }
                }
            }
        } catch (Throwable ignored) {}
        return null;
    }

    private String lookupContactNameByNumber(String number) {
        if (checkSelfPermission("android.permission.READ_CONTACTS") != PackageManager.PERMISSION_GRANTED) {
            return number;
        }
        try {
            Uri uri = Uri.withAppendedPath(ContactsContract.PhoneLookup.CONTENT_FILTER_URI, Uri.encode(number));
            try (Cursor c = getContentResolver().query(uri, new String[]{ContactsContract.PhoneLookup.DISPLAY_NAME}, null, null, null)) {
                if (c != null && c.moveToFirst()) {
                    String name = c.getString(0);
                    if (name != null && !name.isEmpty()) return name;
                }
            }
        } catch (Throwable ignored) {}
        return number;
    }

    private Bitmap iconToBitmap(Icon icon) {
        if (icon == null || Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return null;
        Drawable d = icon.loadDrawable(this);
        if (d == null) return null;
        if (d instanceof BitmapDrawable && ((BitmapDrawable) d).getBitmap() != null) {
            return ((BitmapDrawable) d).getBitmap();
        }
        int w = Math.max(1, d.getIntrinsicWidth() > 0 ? d.getIntrinsicWidth() : 128);
        int h = Math.max(1, d.getIntrinsicHeight() > 0 ? d.getIntrinsicHeight() : 128);
        Bitmap bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888);
        Canvas canvas = new Canvas(bmp);
        d.setBounds(0, 0, w, h);
        d.draw(canvas);
        return bmp;
    }

    private static Bitmap scaleBitmapMax(Bitmap src, int maxDim) {
        int w = src.getWidth();
        int h = src.getHeight();
        if (w <= maxDim && h <= maxDim) return src;
        float ratio = Math.min((float) maxDim / w, (float) maxDim / h);
        return Bitmap.createScaledBitmap(src, Math.max(1, Math.round(w * ratio)), Math.max(1, Math.round(h * ratio)), true);
    }

    private static void pruneDir(File dir, int maxFiles) {
        File[] files = dir.listFiles();
        if (files == null || files.length <= maxFiles) return;
        Arrays.sort(files, (a, b) -> Long.compare(b.lastModified(), a.lastModified()));
        for (int i = maxFiles; i < files.length; i++) {
            //noinspection ResultOfMethodCallIgnored
            files[i].delete();
        }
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

    private static boolean isNoisyCategory(Notification n) {
        String cat = n.category;
        if (cat == null) return false;
        return Notification.CATEGORY_PROMO.equals(cat)
                || Notification.CATEGORY_RECOMMENDATION.equals(cat)
                || Notification.CATEGORY_SERVICE.equals(cat)
                || Notification.CATEGORY_PROGRESS.equals(cat)
                || Notification.CATEGORY_TRANSPORT.equals(cat);
    }

    private static Notification.Action findReplyAction(Notification n) {
        if (n.actions == null) return null;
        for (Notification.Action a : n.actions) {
            if (a != null && a.getRemoteInputs() != null && a.getRemoteInputs().length > 0) {
                return a;
            }
        }
        return null;
    }

    private static Notification.Action findMarkReadAction(Notification n) {
        if (n.actions == null) return null;
        for (Notification.Action a : n.actions) {
            if (a == null || a.title == null) continue;
            String t = a.title.toString().toLowerCase();
            if (t.contains("mark as read") || t.equals("read") || t.contains("mark read")) {
                return a;
            }
        }
        return null;
    }

    private static String extractSenderName(Bundle extras, String fallbackTitle) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            Parcelable[] msgs = extras.getParcelableArray(Notification.EXTRA_MESSAGES);
            if (msgs != null && msgs.length > 0 && msgs[msgs.length - 1] instanceof Bundle) {
                Bundle last = (Bundle) msgs[msgs.length - 1];
                Object personObj = last.getParcelable("sender_person");
                if (personObj instanceof Person && ((Person) personObj).getName() != null) {
                    return ((Person) personObj).getName().toString();
                }
            }
        }
        CharSequence conv = extras.getCharSequence(Notification.EXTRA_CONVERSATION_TITLE);
        if (conv != null && conv.length() > 0) return fallbackTitle;
        return fallbackTitle;
    }

    private static int mapPriority(Notification n) {
        if (n.priority >= Notification.PRIORITY_MAX) return 3;
        if (n.priority >= Notification.PRIORITY_HIGH) return 2;
        if (n.priority <= Notification.PRIORITY_LOW) return 0;
        return 1;
    }

    private static String mapCategory(Notification n) {
        if (Notification.CATEGORY_CALL.equals(n.category)) return "call";
        if (Notification.CATEGORY_MESSAGE.equals(n.category) || findReplyAction(n) != null) return "msg";
        if (Notification.CATEGORY_TRANSPORT.equals(n.category)) return "media";
        return "generic";
    }

    private static String safeStr(CharSequence cs) {
        return cs == null ? "" : cs.toString().trim();
    }

    private static String strVal(Map<String, Object> m, String key) {
        if (m == null) return null;
        Object v = m.get(key);
        return v == null ? null : String.valueOf(v);
    }

    private static String clamp(String s, int max) {
        if (s == null) return "";
        return s.length() > max ? s.substring(0, max) + "…" : s;
    }

    private static String sha1Short(String input) {
        try {
            MessageDigest md = MessageDigest.getInstance("SHA-1");
            byte[] dig = md.digest(input.getBytes(StandardCharsets.UTF_8));
            StringBuilder sb = new StringBuilder(16);
            for (int i = 0; i < 8 && i < dig.length; i++) {
                sb.append(String.format("%02x", dig[i]));
            }
            return sb.toString();
        } catch (Throwable t) {
            return Integer.toHexString(input.hashCode());
        }
    }
}
