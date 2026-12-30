package in.sj010.adbble.service;

import in.sj010.adbble.ble.BleAdbSettings;
import in.sj010.adbble.clipboard.ClipboardHistory;
import in.sj010.adbble.notify.NotificationForwarder;
import in.sj010.adbble.usage.UsageTracker;

import android.content.Context;

import java.util.Map;

/** Applies CB06 forwarder, DND, app limit and clipboard settings from the Mac. */
final class ForwarderConfigApplier {
    private final Context context;
    private final LinkController link;
    private final ClipboardController clipboard;
    private final EndpointController endpoint;
    private final TelemetryController telemetry;
    private final SystemController system;

    ForwarderConfigApplier(Context context, LinkController link, ClipboardController clipboard,
                           EndpointController endpoint, TelemetryController telemetry,
                           SystemController system) {
        this.context = context;
        this.link = link;
        this.clipboard = clipboard;
        this.endpoint = endpoint;
        this.telemetry = telemetry;
        this.system = system;
    }

    void apply(Map<String, Object> map) {
        NotificationForwarder nf = NotificationForwarder.getInstance();
        if (map.get("forwarding") instanceof Boolean) {
            // Explicit Mac intent: stop/start forwarding here, in addition to
            // the CB06 subscription gate.
            link.setNotifForwardingRequested((Boolean) map.get("forwarding"));
            link.applyForwardingGate(true);
        }
        if (nf != null) {
            if (map.get("screenGate") instanceof Boolean) {
                nf.setScreenGateEnabled((Boolean) map.get("screenGate"));
            }
            if (map.get("dndSync") instanceof Boolean) {
                nf.setDndSyncEnabled((Boolean) map.get("dndSync"));
            }
        }
        UsageTracker usage = telemetry.usageTracker();
        if (map.get("maxApps") instanceof Number && usage != null) {
            int maxApps = ((Number) map.get("maxApps")).intValue();
            if (usage.setMaxTopApps(maxApps)) {
                endpoint.broadcastNotifConfig();
            }
        }
        ClipboardHistory history = clipboard.history();
        if (map.get("clipRetentionHours") instanceof Number && history != null) {
            history.setRetentionHours(((Number) map.get("clipRetentionHours")).intValue());
            context.getSharedPreferences(AdbBleService.SERVICE_PREFS, Context.MODE_PRIVATE).edit()
                    .putInt(AdbBleService.KEY_CLIP_RETENTION_HOURS, history.getRetentionHours())
                    .apply();
        }
        BleAdbSettings.applyMacConfig(context, map, system.bleServer());
        if (Boolean.TRUE.equals(map.get("clearClipHistory")) && history != null) {
            clipboard.clearHistoryAsync();
        }
    }
}
