package in.sj010.adbble.notify;

import in.sj010.adbble.service.AdbBleService;

import android.app.RemoteInput;
import android.service.notification.NotificationListenerService;
import android.util.Log;

import java.util.Map;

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
