package in.sj010.adbble.notify;

import in.sj010.adbble.usage.UsageTracker;

import android.app.Notification;
import android.app.NotificationManager;
import android.content.Context;
import android.os.Bundle;
import android.service.notification.StatusBarNotification;
import android.telecom.TelecomManager;
import android.telephony.TelephonyManager;

import java.util.LinkedHashMap;
import java.util.Map;

final class NotificationForwarderPolicy {
    private final NotificationForwarderState state;
    private final NotificationForwarderReceivers receivers;

    NotificationForwarderPolicy(NotificationForwarderState state,
                                NotificationForwarderReceivers receivers) {
        this.state = state;
        this.receivers = receivers;
    }

    void recordPosted(StatusBarNotification sbn, Notification n, String pkg, UsageTracker tracker, boolean isCall) {
        if (!isCall && tracker != null && pkg != null) {
            String key = sbn.getKey();
            boolean isNewPost = !state.seenNotifPkgs.containsKey(key);
            state.seenNotifPkgs.put(key, pkg);
            boolean interactiveType = Notification.CATEGORY_MESSAGE.equals(n.category)
                    || Notification.CATEGORY_EMAIL.equals(n.category)
                    || Notification.CATEGORY_EVENT.equals(n.category)
                    || NotificationMeta.findReplyAction(n) != null;
            tracker.recordNotifPosted(pkg, interactiveType, isNewPost);
        }
    }
    // MARK: - Helpers

    boolean isBlockedByDnd(Notification n) {
        try {
            NotificationManager nm = (NotificationManager) state.service.getSystemService(Context.NOTIFICATION_SERVICE);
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
    boolean isForwardingBlocked(UsageTracker tracker, String pkg, Notification n) {
        if (tracker == null) return true;
        tracker.refreshIfStale();
        if (!tracker.isAppAllowed(pkg)) return true;

        if (state.screenGateEnabled && state.isScreenOn()) {
            return true;
        }

        if (state.dndSyncEnabled && isBlockedByDnd(n)) {
            return true;
        }
        return false;
    }
    boolean isSuppressedPost(StatusBarNotification sbn, Notification n, boolean isCall) {
        // Ignore ongoing silent/progress-only foreground service banners except calls
        if (!isCall && (sbn.isOngoing() || (n.flags & Notification.FLAG_GROUP_SUMMARY) != 0)) {
            return true;
        }
        if (!isCall && NotificationMeta.isNoisyCategory(n)) {
            return true;
        }

        if (!isCall && receivers.isLowImportance(sbn, n)) {
            return true;
        }
        return false;
    }
    void handleCallNotification(StatusBarNotification sbn) {
        Notification notif = sbn.getNotification();
        Bundle extras = notif != null && notif.extras != null ? notif.extras : Bundle.EMPTY;
        String caller = NotificationMeta.safeStr(extras.getCharSequence(Notification.EXTRA_TITLE));
        if (caller.isEmpty()) return;
        final StatusBarNotification ref = sbn;
        state.worker.execute(() -> {
            String contactHash = state.assets.prepareContactPhotoHash(extras, ref.getKey(), caller);
            Map<String, Object> m = new LinkedHashMap<>();
            m.put("state", TelephonyManager.EXTRA_STATE_RINGING.equals(state.lastCallState) ? "ringing" : "active");
            m.put("name", NotificationMeta.clamp(caller, 80));
            m.put("nk", ref.getKey());
            if (contactHash != null) {
                m.put("cp", true);
                m.put("ch", contactHash);
            }
            state.emitFrame(NotificationForwarderState.MSG_CALL, m);
        });
    }
    void enqueueBatch(Map<String, Object> notifMap) {
        state.batchQueue.add(notifMap);
        state.handler.removeCallbacks(state.flushBatchRunnable);
        if (state.batchQueue.size() >= 6) {
            state.flushBatch();
        } else {
            state.handler.postDelayed(state.flushBatchRunnable, NotificationForwarderState.BATCH_WINDOW_MS);
        }
    }
    boolean isDefaultDialerPackage(String pkg) {
        if (pkg == null) return false;
        try {
            TelecomManager tm = (TelecomManager) state.service.getSystemService(Context.TELECOM_SERVICE);
            return tm != null && pkg.equals(tm.getDefaultDialerPackage());
        } catch (Throwable t) {
            return false;
        }
    }
}
