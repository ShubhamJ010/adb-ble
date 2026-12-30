package in.sj010.adbble.notify;

import in.sj010.adbble.service.AdbBleService;

import android.util.Log;

import java.util.Map;

/** CB06 actions from the Mac: dismiss, reply, mark read, call, media, open. */
final class NotificationForwarderCommands {
    private final NotificationForwarderState state;
    private final NotificationForwarderRouting routing;
    private final NotificationForwarderRemoval removal;

    NotificationForwarderCommands(NotificationForwarderState state,
                                  NotificationForwarderRouting routing,
                                  NotificationForwarderRemoval removal) {
        this.state = state;
        this.routing = routing;
        this.removal = removal;
    }

    void handleCommandFromMac(byte opcode, Map<String, Object> payload) {
        switch (opcode) {
            case 0x02: handleDismissCommand(payload); break; // Dismiss notification
            case 0x10: handleReplyCommand(payload); break; // Inline reply via RemoteInput
            case 0x11: handleMarkReadCommand(payload); break; // Mark as read
            case 0x12: routing.executeCallAction(NotificationMeta.strVal(payload, "action")); break;
            case 0x13: state.media.execute(NotificationMeta.strVal(payload, "cmd")); break;
            case 0x1C: handleOpenCommand(payload); break; // Tap notification on the phone
            default: break;
        }
    }
    private void handleDismissCommand(Map<String, Object> payload) {
        String nk = NotificationMeta.strVal(payload, "nk");
        if (nk == null) return;
        ActiveNotifRecord rec = state.activeNotifs.remove(nk);
        String pkg = rec != null ? rec.pkg : state.seenNotifPkgs.remove(nk);
        AdbBleService svc = AdbBleService.getInstance();
        if (pkg != null && svc != null && svc.getUsageTracker() != null) {
            svc.getUsageTracker().recordDismiss(pkg, 1);
        }
        try { state.service.cancelNotification(nk); } catch (Throwable t) { Log.w(NotificationForwarderState.TAG, "cancelNotification failed", t); }
    }
    private void handleReplyCommand(Map<String, Object> payload) {
        String nk = NotificationMeta.strVal(payload, "nk");
        String replyText = NotificationMeta.strVal(payload, "text");
        if (nk != null && replyText != null && !replyText.isEmpty()) {
            removal.executeInlineReply(nk, replyText);
        }
    }
    private void handleMarkReadCommand(Map<String, Object> payload) {
        String nk = NotificationMeta.strVal(payload, "nk");
        if (nk != null) removal.executeMarkRead(nk);
    }
    private void handleOpenCommand(Map<String, Object> payload) {
        String nk = NotificationMeta.strVal(payload, "nk");
        if (nk != null) removal.executeOpenNotification(nk);
    }
}
