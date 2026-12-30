package in.sj010.adbble.service;

import in.sj010.adbble.ble.BleClipboardServer;
import in.sj010.adbble.usage.UsageTracker;

import android.content.Context;

import java.util.concurrent.ExecutorService;

/** Owns usage tracking and device telemetry, and wires their BLE listeners. */
final class TelemetryController {
    private final Context context;
    private final ExecutorService ioExecutor;

    private LinkController link;
    private ClipboardController clipboard;
    private EndpointController endpoint;
    private NotificationCommandRouter router;

    private UsageTracker usageTracker;
    private DeviceTelemetryMonitor telemetryMonitor;

    TelemetryController(Context context, ExecutorService ioExecutor) {
        this.context = context;
        this.ioExecutor = ioExecutor;
    }

    void bind(LinkController link, ClipboardController clipboard, EndpointController endpoint,
              NotificationCommandRouter router) {
        this.link = link;
        this.clipboard = clipboard;
        this.endpoint = endpoint;
        this.router = router;
    }

    UsageTracker usageTracker() {
        return usageTracker;
    }

    DeviceTelemetryMonitor monitor() {
        return telemetryMonitor;
    }

    void init() {
        usageTracker = new UsageTracker(context);
        telemetryMonitor = new DeviceTelemetryMonitor(context);
        telemetryMonitor.setHeavyExecutor(ioExecutor);
        telemetryMonitor.setListener(payload -> {
            BleClipboardServer ble = clipboard.ble();
            if (ble != null) {
                ble.notifyTelemetry(payload);
            }
        });
        BleClipboardServer ble = clipboard.ble();
        if (ble == null) return;
        ble.setTelemetryProvider(() -> telemetryMonitor.toCborBytes());
        ble.setTelemetrySubscriptionListener(device -> ServiceIo.runOnIo(ioExecutor, () -> {
            if (telemetryMonitor != null) {
                telemetryMonitor.emitForSubscriber();
            }
        }));
        ble.setNotifConfigProvider(endpoint::buildNotifConfigCbor);
        ble.setNotifSubscriptionListener(link::handleNotifSubscription);
        ble.setNotifCommandListener((device, opcode, body) -> router.handleNotifCommand(opcode, body));
    }

    void onDeviceNotificationsChanged() {
        if (link.isMacConnected() && telemetryMonitor != null) {
            telemetryMonitor.notifyNotificationsChanged();
        }
    }

    void stop() {
        if (telemetryMonitor != null) telemetryMonitor.stop();
        if (usageTracker != null) usageTracker.flushStatsIfDirty();
    }
}
