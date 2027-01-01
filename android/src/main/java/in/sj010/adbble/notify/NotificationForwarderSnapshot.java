package in.sj010.adbble.notify;

import in.sj010.adbble.protocol.CborCodec;
import in.sj010.adbble.usage.UsageTracker;

import android.app.Notification;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.os.Bundle;
import android.service.notification.NotificationListenerService;
import android.service.notification.StatusBarNotification;
import android.telephony.TelephonyManager;
import android.util.Log;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

final class NotificationForwarderSnapshot {
    private final NotificationForwarderState state;

    NotificationForwarderSnapshot(NotificationForwarderState state) {
        this.state = state;
    }

    int countVisibleNotifications() {
        if (!state.listenerConnected) return 0;
        try {
            StatusBarNotification[] active = state.service.getActiveNotifications();
            if (active == null) return 0;
            NotificationListenerService.RankingMap rm = state.service.getCurrentRanking();
            NotificationListenerService.Ranking ranking = new NotificationListenerService.Ranking();
            String ownPkg = state.service.getPackageName();
            int count = 0;
            for (StatusBarNotification sbn : active) {
                if (state.isVisibleNotification(sbn, rm, ranking, ownPkg)) {
                    count++;
                }
            }
            return count;
        } catch (Throwable t) {
            Log.w(NotificationForwarderState.TAG, "Could not count visible notifications", t);
            return 0;
        }
    }
    /**
     * On-demand snapshot of currently visible active notifications for apps NOT
     * already covered by pinned/top forwarding.
     */
    byte[] snapshotNonAllowedActiveCbor(UsageTracker tracker) {
        List<Map<String, Object>> out = new ArrayList<>();
        if (!state.listenerConnected) return CborCodec.encode(out);
        try {
            StatusBarNotification[] active = state.service.getActiveNotifications();
            if (active == null || active.length == 0) return CborCodec.encode(out);
            List<StatusBarNotification> filtered = filterSnapshotNotifications(active, tracker);
            filtered.sort((a, b) -> Long.compare(b.getPostTime(), a.getPostTime()));
            android.content.pm.PackageManager pm = state.service.getPackageManager();
            int limit = Math.min(40, filtered.size());
            for (int i = 0; i < limit; i++) {
                out.add(snapshotEntry(filtered.get(i), pm));
            }
        } catch (Throwable t) {
            Log.w(NotificationForwarderState.TAG, "Could not snapshot non-allowed active notifications", t);
        }
        return CborCodec.encode(out);
    }
    private List<StatusBarNotification> filterSnapshotNotifications(StatusBarNotification[] active,
                                                                   UsageTracker tracker) {
        NotificationListenerService.RankingMap rm = state.service.getCurrentRanking();
        NotificationListenerService.Ranking ranking = new NotificationListenerService.Ranking();
        String ownPkg = state.service.getPackageName();
        List<StatusBarNotification> filtered = new ArrayList<>();
        for (StatusBarNotification sbn : active) {
            if (!state.isVisibleNotification(sbn, rm, ranking, ownPkg)) continue;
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
        boolean hasRemoteInput = NotificationMeta.findReplyAction(n) != null;
        boolean hasMarkRead = NotificationMeta.findMarkReadAction(n) != null;
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("nk", sbn.getKey());
        m.put("pkg", pkg);
        m.put("h", CborCodec.appHash16(pkg));
        m.put("app", NotificationMeta.clamp(appLabel, 48));
        m.put("t", title);
        m.put("b", body);
        m.put("ts", sbn.getPostTime() / 1000L);
        m.put("ri", hasRemoteInput);
        m.put("mr", hasMarkRead);
        if (!sender.isEmpty()) m.put("sn", NotificationMeta.clamp(sender, 64));
        return m;
    }
    void emitScreenState() {
        emitScreenState(state.isScreenOn(), false);
    }
    void emitScreenState(boolean on, boolean force) {
        if (!force && !state.forwardingEnabled) return;
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("on", on);
        state.emitFrame(NotificationForwarderState.MSG_SCREEN, m);
    }
    void handlePhoneStateIntent(Intent intent) {
        String callState = intent.getStringExtra(TelephonyManager.EXTRA_STATE);
        if (callState == null || callState.equals(state.lastCallState)) return;
        state.lastCallState = callState;
        if (!state.forwardingEnabled) return;

        String mapped;
        if (TelephonyManager.EXTRA_STATE_RINGING.equals(callState)) mapped = "ringing";
        else if (TelephonyManager.EXTRA_STATE_OFFHOOK.equals(callState)) mapped = "active";
        else mapped = "ended";

        final String rawNumber = NotificationMeta.safeStr(intent.getStringExtra(TelephonyManager.EXTRA_INCOMING_NUMBER));
        state.worker.execute(() -> {
            if (!state.forwardingEnabled) return;
            String number = rawNumber;
            if (number.isEmpty() && "active".equals(mapped)) {
                number = state.assets.lastOutgoingNumber();
            }
            String callerName = number.isEmpty() ? "" : state.assets.contactName(number);
            String contactHash = !number.isEmpty() ? state.assets.prepareContactPhotoByLookup(callerName, number) : null;

            Map<String, Object> m = new LinkedHashMap<>();
            m.put("state", mapped);
            if (!callerName.isEmpty()) m.put("name", callerName);
            if (!number.isEmpty()) m.put("number", number);
            if (contactHash != null) {
                m.put("cp", true);
                m.put("ch", contactHash);
            }
            state.emitFrame(NotificationForwarderState.MSG_CALL, m);
        });
    }
    void emitBatteryAlert(int pct) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("pct", pct);
        m.put("charging", false);
        state.emitFrame(NotificationForwarderState.MSG_BATTERY, m);
    }
    void setScreenGateEnabled(boolean enabled) {
        state.screenGateEnabled = enabled;
    }
}
