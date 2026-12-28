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
abstract class NotificationForwarderRouting extends NotificationForwarderPolicy {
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
        synchronized (dedupLock()) {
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
        worker.execute(() -> buildAndQueueNotification(sbnRef, tracker));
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
    /** Answers an explicit Mac request even when forwarding is currently idle. */
    public void emitCurrentScreenState() {
        boolean on = isScreenOn();
        emitScreenState(on, true);
        Log.i(TAG, "Reported requested screen state: " + on);
    }
}
