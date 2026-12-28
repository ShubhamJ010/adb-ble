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
public final class NotificationForwarder extends NotificationForwarderRemoval {
    @Override
    NotificationForwarder self() {
        return this;
    }

    // MARK: - Actions from Mac (Reply / Dismiss / Mark Read / Call / Media)

    public void handleCommandFromMac(byte opcode, Map<String, Object> payload) {
        switch (opcode) {
            case 0x02: handleDismissCommand(payload); break; // Dismiss notification
            case 0x10: handleReplyCommand(payload); break; // Inline reply via RemoteInput
            case 0x11: handleMarkReadCommand(payload); break; // Mark as read
            case 0x12: executeCallAction(NotificationMeta.strVal(payload, "action")); break;
            case 0x13: media.execute(NotificationMeta.strVal(payload, "cmd")); break;
            case 0x1C: handleOpenCommand(payload); break; // Tap notification on the phone
            default: break;
        }
    }
    private void handleDismissCommand(Map<String, Object> payload) {
        String nk = NotificationMeta.strVal(payload, "nk");
        if (nk == null) return;
        ActiveNotifRecord rec = activeNotifs.remove(nk);
        String pkg = rec != null ? rec.pkg : seenNotifPkgs.remove(nk);
        AdbBleService svc = AdbBleService.getInstance();
        if (pkg != null && svc != null && svc.getUsageTracker() != null) {
            svc.getUsageTracker().recordDismiss(pkg, 1);
        }
        try { cancelNotification(nk); } catch (Throwable t) { Log.w(TAG, "cancelNotification failed", t); }
    }
    private void handleReplyCommand(Map<String, Object> payload) {
        String nk = NotificationMeta.strVal(payload, "nk");
        String replyText = NotificationMeta.strVal(payload, "text");
        if (nk != null && replyText != null && !replyText.isEmpty()) {
            executeInlineReply(nk, replyText);
        }
    }
    private void handleMarkReadCommand(Map<String, Object> payload) {
        String nk = NotificationMeta.strVal(payload, "nk");
        if (nk != null) executeMarkRead(nk);
    }
    private void handleOpenCommand(Map<String, Object> payload) {
        String nk = NotificationMeta.strVal(payload, "nk");
        if (nk != null) executeOpenNotification(nk);
    }
}
