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
abstract class NotificationForwarderSnapshot extends NotificationForwarderState {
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
            List<StatusBarNotification> filtered = filterSnapshotNotifications(active, tracker);
            filtered.sort((a, b) -> Long.compare(b.getPostTime(), a.getPostTime()));
            android.content.pm.PackageManager pm = getPackageManager();
            int limit = Math.min(40, filtered.size());
            for (int i = 0; i < limit; i++) {
                out.add(snapshotEntry(filtered.get(i), pm));
            }
        } catch (Throwable t) {
            Log.w(TAG, "Could not snapshot non-allowed active notifications", t);
        }
        return CborCodec.encode(out);
    }
    private List<StatusBarNotification> filterSnapshotNotifications(StatusBarNotification[] active,
                                                                   UsageTracker tracker) {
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
        return filtered;
    }
    private Map<String, Object> snapshotEntry(StatusBarNotification sbn,
                                              android.content.pm.PackageManager pm) {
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
        return m;
    }
    public void emitScreenState() {
        emitScreenState(isScreenOn(), false);
    }
    void emitScreenState(boolean on, boolean force) {
        if (!force && !forwardingEnabled) return;
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("on", on);
        emitFrame(MSG_SCREEN, m);
    }
    void handlePhoneStateIntent(Intent intent) {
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
    void emitBatteryAlert(int pct) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("pct", pct);
        m.put("charging", false);
        emitFrame(MSG_BATTERY, m);
    }
    public void setScreenGateEnabled(boolean enabled) {
        this.screenGateEnabled = enabled;
    }
}
