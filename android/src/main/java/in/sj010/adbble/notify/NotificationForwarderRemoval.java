package in.sj010.adbble.notify;

import in.sj010.adbble.service.AdbBleService;
import in.sj010.adbble.usage.UsageTracker;

import android.app.Notification;
import android.app.NotificationManager;
import android.app.RemoteInput;
import android.content.Context;
import android.content.Intent;
import android.os.Bundle;
import android.service.notification.NotificationListenerService;
import android.service.notification.StatusBarNotification;
import android.util.Log;

import java.util.LinkedHashMap;
import java.util.Map;

final class NotificationForwarderRemoval {
    private final NotificationForwarderState state;
    private final NotificationForwarderPolicy policy;
    private final NotificationForwarderRouting routing;

    NotificationForwarderRemoval(NotificationForwarderState state,
                                 NotificationForwarderPolicy policy,
                                 NotificationForwarderRouting routing) {
        this.state = state;
        this.policy = policy;
        this.routing = routing;
    }

    void onNotificationRemoved(StatusBarNotification sbn, int reason) {
        if (sbn == null) return;
        String key = sbn.getKey();
        AdbBleService svc = AdbBleService.getInstance();
        // Idle gate: no Mac or no forwarding means no stats, prefs writes,
        // device-change wakeups, or frames on notification removals. Still drop
        // the removed key so reconnect starts with a clean cache.
        if (svc == null || !svc.isMacConnected() || !state.forwardingEnabled) {
            state.activeNotifs.remove(key);
            state.seenNotifPkgs.remove(key);
            return;
        }
        boolean had = state.activeNotifs.remove(key) != null;
        String cachedPkg = state.seenNotifPkgs.remove(key);
        String pkg = sbn.getPackageName() != null ? sbn.getPackageName() : cachedPkg;
        state.notifyDeviceChange();
        recordRemovalInteraction(svc, pkg, reason);
        emitCallEndedIfNeeded(sbn, key);
        if (had && state.forwardingEnabled) {
            Map<String, Object> m = new LinkedHashMap<>();
            m.put("nk", key);
            state.emitFrame(NotificationForwarderState.MSG_REMOVED, m);
        }
        state.media.handleTransportRemoved(sbn);
    }
    private void recordRemovalInteraction(AdbBleService svc, String pkg, int reason) {
        if (pkg == null) return;
        if (reason == NotificationListenerService.REASON_CLICK) {
            routing.recordInteractionAndMaybePush(svc, pkg, 5);
        } else if (reason == NotificationListenerService.REASON_CANCEL
                || reason == NotificationListenerService.REASON_CANCEL_ALL) {
            UsageTracker tracker = svc.getUsageTracker();
            if (tracker != null && tracker.recordDismiss(pkg, 1)) {
                svc.broadcastNotifConfigIfSubscribed();
            }
        }
    }
    // VoIP calls (WhatsApp etc.) never fire telephony broadcasts, so their call
    // notification disappearing IS the call ending. The default dialer's
    // notification is excluded: telephony owns PSTN lifecycle and its removal
    // at answer would kill a live call UI.
    private void emitCallEndedIfNeeded(StatusBarNotification sbn, String key) {
        Notification removedNotif = sbn.getNotification();
        if (!state.forwardingEnabled || removedNotif == null
                || !Notification.CATEGORY_CALL.equals(removedNotif.category)
                || policy.isDefaultDialerPackage(sbn.getPackageName())) {
            return;
        }
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("state", "ended");
        m.put("nk", key);
        state.emitFrame(NotificationForwarderState.MSG_CALL, m);
    }
    void executeInlineReply(String notifKey, String replyText) {
        ActiveNotifRecord rec = state.activeNotifs.get(notifKey);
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
            rec.replyAction.actionIntent.send(state.service, 0, fill);
            routing.recordInteractionAndMaybePush(AdbBleService.getInstance(), rec.pkg, 6);
            Log.i(NotificationForwarderState.TAG, "Sent inline reply via RemoteInput for key=" + notifKey);
        } catch (Throwable t) {
            Log.w(NotificationForwarderState.TAG, "Failed sending RemoteInput reply", t);
        }
    }
    void executeMarkRead(String notifKey) {
        ActiveNotifRecord rec = state.activeNotifs.get(notifKey);
        String pkg = rec != null ? rec.pkg : state.seenNotifPkgs.get(notifKey);
        if (rec != null && rec.markReadAction != null && rec.markReadAction.actionIntent != null) {
            try {
                rec.markReadAction.actionIntent.send(state.service, 0, null);
                state.activeNotifs.remove(notifKey);
                routing.recordInteractionAndMaybePush(AdbBleService.getInstance(), pkg, 4);
                Log.i(NotificationForwarderState.TAG, "Fired mark-read action for key=" + notifKey);
                return;
            } catch (Throwable t) {
                Log.w(NotificationForwarderState.TAG, "Mark-read action send failed", t);
            }
        }
        // Only update interaction stats when no native Mark-Read action exists;
        // do not cancelNotification() so notifications kept on the phone stay intact.
        state.activeNotifs.remove(notifKey);
        if (pkg != null) {
            routing.recordInteractionAndMaybePush(AdbBleService.getInstance(), pkg, 4);
        }
    }
    // Simulate the user tapping the notification in the shade: fire its
    // content intent (opens the app/chat, e.g. a WhatsApp conversation),
    // then cancel it like a real tap dismisses it with autoCancel. The
    // Mac opens the same app in single-app mirror right after, moving
    // the just-opened task to the virtual display. No interaction stat:
    // the foreground open is credited by UsageTracker itself.
    void executeOpenNotification(String notifKey) {
        ActiveNotifRecord rec = state.activeNotifs.get(notifKey);
        if (rec == null || rec.contentIntent == null) return;
        try {
            rec.contentIntent.send(state.service, 0, null);
            Log.i(NotificationForwarderState.TAG, "Fired notification content intent for key=" + notifKey);
        } catch (Throwable t) {
            Log.w(NotificationForwarderState.TAG, "Content intent send failed", t);
            return;
        }
        try { state.service.cancelNotification(notifKey); }
        catch (Throwable t) { Log.w(NotificationForwarderState.TAG, "cancelNotification failed", t); }
    }
    int getCurrentDndFilter() {
        try {
            NotificationManager nm = (NotificationManager) state.service.getSystemService(Context.NOTIFICATION_SERVICE);
            return nm != null ? nm.getCurrentInterruptionFilter() : NotificationManager.INTERRUPTION_FILTER_ALL;
        } catch (Throwable t) {
            return NotificationManager.INTERRUPTION_FILTER_ALL;
        }
    }
}
