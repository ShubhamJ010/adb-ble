package in.sj010.adbble.notify;

import in.sj010.adbble.ble.BleAdbSettings;
import in.sj010.adbble.clipboard.ClipboardHistory;
import in.sj010.adbble.receiver.EventBridge;
import in.sj010.adbble.service.AdbBleService;
import in.sj010.adbble.usage.UsageTracker;

import android.content.Context;

import java.util.Map;

/** Applies CB06 forwarder, DND, app limit and clipboard settings from the Mac. */
final class ForwarderConfigApplier {
    private final Context context;
    private final NotificationCommandRouter.Host host;

    ForwarderConfigApplier(Context context, NotificationCommandRouter.Host host) {
        this.context = context;
        this.host = host;
    }

    void apply(Map<String, Object> map) {
        applyForwarderFlags(map);
        applyLimitsAndHistory(map);
        BleAdbSettings.applyMacConfig(context, map, host.bleServer());
        EventBridge.applyMacConfig(context, map);
        applyEventBridgeSetup(map);
        if (Boolean.TRUE.equals(map.get("clearClipHistory")) && host.history() != null) {
            host.clearHistoryAsync();
        }
    }

    private void applyForwarderFlags(Map<String, Object> map) {
        if (map.get("forwarding") instanceof Boolean) {
            // Explicit Mac intent: stop/start forwarding here, in addition to
            // the CB06 subscription gate.
            host.setNotifForwardingRequested((Boolean) map.get("forwarding"));
            host.applyForwardingGate(true);
        }
        NotificationForwarder nf = NotificationForwarder.getInstance();
        if (nf == null) {
            return;
        }
        if (map.get("screenGate") instanceof Boolean) {
            nf.setScreenGateEnabled((Boolean) map.get("screenGate"));
        }
        if (map.get("dndSync") instanceof Boolean) {
            nf.setDndSyncEnabled((Boolean) map.get("dndSync"));
        }
    }

    private void applyLimitsAndHistory(Map<String, Object> map) {
        UsageTracker usage = host.usageTracker();
        if (map.get("maxApps") instanceof Number && usage != null) {
            int maxApps = ((Number) map.get("maxApps")).intValue();
            if (usage.setMaxTopApps(maxApps)) {
                host.broadcastNotifConfig();
            }
        }
        ClipboardHistory history = host.history();
        if (map.get("clipRetentionHours") instanceof Number && history != null) {
            history.setRetentionHours(((Number) map.get("clipRetentionHours")).intValue());
            context.getSharedPreferences(AdbBleService.SERVICE_PREFS, Context.MODE_PRIVATE).edit()
                    .putInt(AdbBleService.KEY_CLIP_RETENTION_HOURS, history.getRetentionHours())
                    .apply();
        }
    }

    private void applyEventBridgeSetup(Map<String, Object> map) {
        if (!Boolean.TRUE.equals(map.get("eventNotify")) || !Boolean.TRUE.equals(map.get("eventEnabled"))) {
            return;
        }
        HandoverNotifications hn = host.handoverNotifications();
        Object tokenObj = map.get("eventToken");
        String eventToken = tokenObj instanceof String ? (String) tokenObj : "";
        if (hn != null && !eventToken.isEmpty()) {
            hn.postEventBridgeSetup(eventToken);
        }
    }
}
