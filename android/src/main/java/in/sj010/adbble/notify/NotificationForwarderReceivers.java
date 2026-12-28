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
abstract class NotificationForwarderReceivers extends NotificationForwarderSnapshot {
    void handleBatteryIntent(Intent intent) {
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
    // MARK: - System Receivers (Screen, Battery, Calls)

    void registerSystemReceivers() {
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
    boolean isLowImportance(StatusBarNotification sbn, Notification n) {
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
    public boolean pauseMedia() {
        return media.pause();
    }
}
