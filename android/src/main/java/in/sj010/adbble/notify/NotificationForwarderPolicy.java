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
abstract class NotificationForwarderPolicy extends NotificationForwarderReceivers {
    void recordPosted(StatusBarNotification sbn, Notification n, String pkg, UsageTracker tracker, boolean isCall) {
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
    // MARK: - Helpers

    boolean isBlockedByDnd(Notification n) {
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
    boolean isForwardingBlocked(UsageTracker tracker, String pkg, Notification n) {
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
    boolean isSuppressedPost(StatusBarNotification sbn, Notification n, boolean isCall) {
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
    void handleCallNotification(StatusBarNotification sbn) {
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
    void enqueueBatch(Map<String, Object> notifMap) {
        batchQueue.add(notifMap);
        handler.removeCallbacks(flushBatchRunnable);
        if (batchQueue.size() >= 6) {
            flushBatch();
        } else {
            handler.postDelayed(flushBatchRunnable, BATCH_WINDOW_MS);
        }
    }
    boolean isDefaultDialerPackage(String pkg) {
        if (pkg == null) return false;
        try {
            TelecomManager tm = (TelecomManager) getSystemService(Context.TELECOM_SERVICE);
            return tm != null && pkg.equals(tm.getDefaultDialerPackage());
        } catch (Throwable t) {
            return false;
        }
    }
}
