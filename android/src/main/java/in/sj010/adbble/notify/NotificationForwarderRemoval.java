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
abstract class NotificationForwarderRemoval extends NotificationForwarderRouting {
    @Override
    public void onNotificationRemoved(StatusBarNotification sbn, RankingMap rankingMap, int reason) {
        if (sbn == null) return;
        String key = sbn.getKey();
        AdbBleService svc = AdbBleService.getInstance();
        // Idle gate: no Mac or no forwarding means no stats, prefs writes,
        // device-change wakeups, or frames on notification removals. Still drop
        // the removed key so reconnect starts with a clean cache.
        if (svc == null || !svc.isMacConnected() || !forwardingEnabled) {
            activeNotifs.remove(key);
            seenNotifPkgs.remove(key);
            return;
        }
        boolean had = activeNotifs.remove(key) != null;
        String cachedPkg = seenNotifPkgs.remove(key);
        String pkg = sbn.getPackageName() != null ? sbn.getPackageName() : cachedPkg;
        notifyDeviceChange();
        recordRemovalInteraction(svc, pkg, reason);
        emitCallEndedIfNeeded(sbn, key);
        if (had && forwardingEnabled) {
            Map<String, Object> m = new LinkedHashMap<>();
            m.put("nk", key);
            emitFrame(MSG_REMOVED, m);
        }
        media.handleTransportRemoved(sbn);
    }
    private void recordRemovalInteraction(AdbBleService svc, String pkg, int reason) {
        if (pkg == null) return;
        if (reason == REASON_CLICK) {
            recordInteractionAndMaybePush(svc, pkg, 5);
        } else if (reason == REASON_CANCEL || reason == REASON_CANCEL_ALL) {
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
        if (!forwardingEnabled || removedNotif == null
                || !Notification.CATEGORY_CALL.equals(removedNotif.category)
                || isDefaultDialerPackage(sbn.getPackageName())) {
            return;
        }
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("state", "ended");
        m.put("nk", key);
        emitFrame(MSG_CALL, m);
    }
    void executeInlineReply(String notifKey, String replyText) {
        ActiveNotifRecord rec = activeNotifs.get(notifKey);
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
            rec.replyAction.actionIntent.send(this, 0, fill);
            recordInteractionAndMaybePush(AdbBleService.getInstance(), rec.pkg, 6);
            Log.i(TAG, "Sent inline reply via RemoteInput for key=" + notifKey);
        } catch (Throwable t) {
            Log.w(TAG, "Failed sending RemoteInput reply", t);
        }
    }
    void executeMarkRead(String notifKey) {
        ActiveNotifRecord rec = activeNotifs.get(notifKey);
        String pkg = rec != null ? rec.pkg : seenNotifPkgs.get(notifKey);
        if (rec != null && rec.markReadAction != null && rec.markReadAction.actionIntent != null) {
            try {
                rec.markReadAction.actionIntent.send(this, 0, null);
                activeNotifs.remove(notifKey);
                recordInteractionAndMaybePush(AdbBleService.getInstance(), pkg, 4);
                Log.i(TAG, "Fired mark-read action for key=" + notifKey);
                return;
            } catch (Throwable t) {
                Log.w(TAG, "Mark-read action send failed", t);
            }
        }
        // Only update interaction stats when no native Mark-Read action exists;
        // do not cancelNotification() so notifications kept on the phone stay intact.
        activeNotifs.remove(notifKey);
        if (pkg != null) {
            recordInteractionAndMaybePush(AdbBleService.getInstance(), pkg, 4);
        }
    }
    // Simulate the user tapping the notification in the shade: fire its
    // content intent (opens the app/chat, e.g. a WhatsApp conversation),
    // then cancel it like a real tap dismisses it with autoCancel. The
    // Mac opens the same app in single-app mirror right after, moving
    // the just-opened task to the virtual display. No interaction stat:
    // the foreground open is credited by UsageTracker itself.
    void executeOpenNotification(String notifKey) {
        ActiveNotifRecord rec = activeNotifs.get(notifKey);
        if (rec == null || rec.contentIntent == null) return;
        try {
            rec.contentIntent.send(this, 0, null);
            Log.i(TAG, "Fired notification content intent for key=" + notifKey);
        } catch (Throwable t) {
            Log.w(TAG, "Content intent send failed", t);
            return;
        }
        try { cancelNotification(notifKey); } catch (Throwable t) { Log.w(TAG, "cancelNotification failed", t); }
    }
    public int getCurrentDndFilter() {
        try {
            NotificationManager nm = (NotificationManager) getSystemService(Context.NOTIFICATION_SERVICE);
            return nm != null ? nm.getCurrentInterruptionFilter() : NotificationManager.INTERRUPTION_FILTER_ALL;
        } catch (Throwable t) {
            return NotificationManager.INTERRUPTION_FILTER_ALL;
        }
    }
}
