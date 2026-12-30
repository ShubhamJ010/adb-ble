package in.sj010.adbble.notify;

import in.sj010.adbble.service.AdbBleService;
import in.sj010.adbble.usage.UsageTracker;

import android.app.Notification;
import android.content.Context;
import android.os.Build;
import android.os.Bundle;
import android.service.notification.StatusBarNotification;
import android.telecom.TelecomManager;
import android.util.Log;

import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.Map;

final class NotificationForwarderRouting {
    private final NotificationForwarderState state;
    private final NotificationForwarderSnapshot snapshot;
    private final NotificationForwarderPolicy policy;

    NotificationForwarderRouting(NotificationForwarderState state,
                                 NotificationForwarderSnapshot snapshot,
                                 NotificationForwarderPolicy policy) {
        this.state = state;
        this.snapshot = snapshot;
        this.policy = policy;
    }

    void buildAndQueueNotification(StatusBarNotification sbn, UsageTracker tracker) {
        Notification n = sbn.getNotification();
        Bundle extras = n.extras != null ? n.extras : Bundle.EMPTY;
        String pkg = sbn.getPackageName();
        UsageTracker.AppEntry appEntry = tracker.resolveEntry(pkg);

        String title = NotificationMeta.clamp(NotificationMeta.safeStr(extras.getCharSequence(Notification.EXTRA_TITLE)), 120);
        CharSequence bigText = extras.getCharSequence(Notification.EXTRA_BIG_TEXT);
        CharSequence rawText = bigText != null ? bigText : extras.getCharSequence(Notification.EXTRA_TEXT);
        String body = NotificationMeta.clamp(NotificationMeta.safeStr(rawText), 600);

        String senderName = NotificationMeta.extractSenderName(extras, title);
        String contactHash = state.assets.prepareContactPhotoHash(extras, sbn.getKey(), senderName);
        String imgKey = state.assets.prepareNotifImageKey(extras, sbn.getKey(), sbn.getPostTime());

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
        state.handler.post(() -> policy.enqueueBatch(m));
    }
    void routePostedNotification(StatusBarNotification sbn, Notification n, String pkg, UsageTracker tracker) {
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
        ActiveNotifRecord prev = state.activeNotifs.get(key);
        if (prev != null) {
            if (bodyHash.equals(prev.lastBodyHash)) {
                return;
            }
            state.activeNotifs.put(key, new ActiveNotifRecord(pkg, bodyHash, replyAction, markReadAction, n.contentIntent));
            Map<String, Object> delta = new LinkedHashMap<>();
            delta.put("nk", key);
            delta.put("t", NotificationMeta.clamp(title, 120));
            delta.put("b", NotificationMeta.clamp(body, 600));
            state.emitFrame(NotificationForwarderState.MSG_DELTA, delta);
            return;
        }

        // Dedup ring check (pkg + title + body within 30s)
        String dedupKey = NotificationMeta.sha1Short(pkg + "|" + title + "|" + body);
        long now = System.currentTimeMillis();
        synchronized (state.dedupLock()) {
            Long seenAt = state.dedupRing.get(dedupKey);
            if (seenAt != null && (now - seenAt) < NotificationForwarderState.DEDUP_WINDOW_MS) {
                return;
            }
            state.dedupRing.put(dedupKey, now);
            while (state.dedupRing.size() > NotificationForwarderState.DEDUP_RING_MAX) {
                Iterator<String> it = state.dedupRing.keySet().iterator();
                if (it.hasNext()) { it.next(); it.remove(); }
            }
        }

        // Bound active cache
        if (state.activeNotifs.size() >= NotificationForwarderState.ACTIVE_NOTIF_MAX) {
            Iterator<String> it = state.activeNotifs.keySet().iterator();
            if (it.hasNext()) { it.next(); it.remove(); }
        }
        state.activeNotifs.put(key, new ActiveNotifRecord(pkg, bodyHash, replyAction, markReadAction, n.contentIntent));

        // Build full CBOR payload off main binder path if images/contacts need extraction
        final StatusBarNotification sbnRef = sbn;
        state.worker.execute(() -> buildAndQueueNotification(sbnRef, tracker));
    }
    // MARK: - Notification Capture

    void onNotificationPosted(StatusBarNotification sbn) {
        if (sbn == null) return;
        Notification n = sbn.getNotification();
        if (n == null) return;

        // Idle gate: no Mac and no forwarding means no capture, ranking,
        // stats persistence, or device-change wakeups on every notification.
        AdbBleService svc = AdbBleService.getInstance();
        if (svc == null || !svc.isMacConnected() || !state.forwardingEnabled) return;

        state.media.refreshFromNotification(sbn);

        boolean isCall = Notification.CATEGORY_CALL.equals(n.category);
        if (policy.isSuppressedPost(sbn, n, isCall)) return;

        String pkg = sbn.getPackageName();
        UsageTracker tracker = svc.getUsageTracker();
        policy.recordPosted(sbn, n, pkg, tracker, isCall);
        state.notifyDeviceChange();

        // Special handling: incoming call notification gives us reliable caller name
        if (isCall) {
            policy.handleCallNotification(sbn);
            return;
        }

        if (policy.isForwardingBlocked(tracker, pkg, n)) return;

        routePostedNotification(sbn, n, pkg, tracker);
    }
    void recordInteractionAndMaybePush(AdbBleService svc, String pkg, int weight) {
        if (svc == null || pkg == null) return;
        UsageTracker tracker = svc.getUsageTracker();
        if (tracker == null) return;
        if (tracker.recordInteraction(pkg, weight)) {
            svc.broadcastNotifConfigIfSubscribed();
        }
    }
    void executeCallAction(String action) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) return;
        try {
            TelecomManager tm = (TelecomManager) state.service.getSystemService(Context.TELECOM_SERVICE);
            if (tm == null) return;
            if ("accept".equals(action)) {
                tm.acceptRingingCall();
            } else if ("reject".equals(action)) {
                tm.endCall();
            }
        } catch (Throwable t) {
            Log.w(NotificationForwarderState.TAG, "Call action failed (" + action + ")", t);
        }
    }
    /** Answers an explicit Mac request even when forwarding is currently idle. */
    void emitCurrentScreenState() {
        boolean on = state.isScreenOn();
        snapshot.emitScreenState(on, true);
        Log.i(NotificationForwarderState.TAG, "Reported requested screen state: " + on);
    }
}
