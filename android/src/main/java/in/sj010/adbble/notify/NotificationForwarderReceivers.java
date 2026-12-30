package in.sj010.adbble.notify;

import android.app.Notification;
import android.app.NotificationManager;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.os.BatteryManager;
import android.os.Build;
import android.service.notification.NotificationListenerService;
import android.service.notification.StatusBarNotification;
import android.telephony.TelephonyManager;
import android.util.Log;

import java.util.ArrayList;
import java.util.List;

final class NotificationForwarderReceivers {
    private final NotificationForwarderState state;
    private final NotificationForwarderSnapshot snapshot;

    NotificationForwarderReceivers(NotificationForwarderState state,
                                   NotificationForwarderSnapshot snapshot) {
        this.state = state;
        this.snapshot = snapshot;
    }

    void handleBatteryIntent(Intent intent) {
        int level = intent.getIntExtra(BatteryManager.EXTRA_LEVEL, -1);
        int scale = intent.getIntExtra(BatteryManager.EXTRA_SCALE, 100);
        int status = intent.getIntExtra(BatteryManager.EXTRA_STATUS, -1);
        boolean charging = status == BatteryManager.BATTERY_STATUS_CHARGING
                || status == BatteryManager.BATTERY_STATUS_FULL;
        if (level < 0 || scale <= 0) return;
        int pct = (level * 100) / scale;
        if (charging || pct > 20) {
            state.lastLowBatteryThreshold = 100;
            return;
        }
        if (!state.forwardingEnabled) return;
        if (pct <= 5 && state.lastLowBatteryThreshold > 5) {
            state.lastLowBatteryThreshold = 5;
            snapshot.emitBatteryAlert(pct);
        } else if (pct <= 15 && state.lastLowBatteryThreshold > 15) {
            state.lastLowBatteryThreshold = 15;
            snapshot.emitBatteryAlert(pct);
        }
    }
    // MARK: - System Receivers (Screen, Battery, Calls)

    void registerSystemReceivers() {
        if (state.systemReceiver != null) return;
        state.systemReceiver = new BroadcastReceiver() {
            @Override
            public void onReceive(Context context, Intent intent) {
                if (intent == null || intent.getAction() == null) return;
                String act = intent.getAction();
                if (Intent.ACTION_SCREEN_ON.equals(act)) {
                    snapshot.emitScreenState(true, false);
                } else if (Intent.ACTION_SCREEN_OFF.equals(act)) {
                    snapshot.emitScreenState(false, false);
                } else if (Intent.ACTION_BATTERY_CHANGED.equals(act)) {
                    handleBatteryIntent(intent);
                } else if (TelephonyManager.ACTION_PHONE_STATE_CHANGED.equals(act)) {
                    snapshot.handlePhoneStateIntent(intent);
                }
            }
        };
        IntentFilter filter = new IntentFilter();
        filter.addAction(Intent.ACTION_SCREEN_ON);
        filter.addAction(Intent.ACTION_SCREEN_OFF);
        filter.addAction(Intent.ACTION_BATTERY_CHANGED);
        filter.addAction(TelephonyManager.ACTION_PHONE_STATE_CHANGED);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            state.service.registerReceiver(state.systemReceiver, filter, Context.RECEIVER_EXPORTED);
        } else {
            state.service.registerReceiver(state.systemReceiver, filter);
        }
    }
    void setForwardingEnabled(boolean enabled) {
        state.forwardingEnabled = enabled;
        state.handler.post(() -> {
            if (state.forwardingEnabled && state.listenerConnected) {
                registerSystemReceivers();
                state.media.setEnabled(true);
                snapshot.emitScreenState();
            } else {
                state.media.setEnabled(false);
                state.unregisterSystemReceivers();
                if (!state.forwardingEnabled) {
                    state.batchQueue.clear();
                    state.handler.removeCallbacks(state.flushBatchRunnable);
                }
            }
        });
    }
    void setDndSyncEnabled(boolean enabled) {
        state.dndSyncEnabled = enabled;
    }
    List<String> getActivePackageHints() {
        List<String> pkgs = new ArrayList<>();
        try {
            StatusBarNotification[] active = state.service.getActiveNotifications();
            NotificationListenerService.RankingMap rm = state.service.getCurrentRanking();
            NotificationListenerService.Ranking ranking = new NotificationListenerService.Ranking();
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
    boolean isLowImportance(StatusBarNotification sbn, Notification n) {
        try {
            NotificationListenerService.RankingMap rm = state.service.getCurrentRanking();
            if (rm != null) {
                NotificationListenerService.Ranking ranking = new NotificationListenerService.Ranking();
                if (rm.getRanking(sbn.getKey(), ranking)) {
                    return ranking.getImportance() <= NotificationManager.IMPORTANCE_LOW;
                }
            }
        } catch (RuntimeException e) {
            Log.w(NotificationForwarderState.TAG, "Ranking lookup failed, fell back to priority", e);
        }
        return n.priority <= Notification.PRIORITY_MIN;
    }
    boolean pauseMedia() {
        return state.media.pause();
    }
}
