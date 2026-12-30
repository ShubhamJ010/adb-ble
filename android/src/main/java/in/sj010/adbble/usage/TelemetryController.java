package in.sj010.adbble.usage;

import in.sj010.adbble.ble.BleClipboardServer;
import in.sj010.adbble.service.ServiceIo;

import android.content.Context;

import java.util.concurrent.ExecutorService;

/** Owns usage tracking and device telemetry, and wires their BLE listeners. */
public final class TelemetryController {
    /** Narrow dependency surface required by telemetry wiring. */
    public interface Host {
        boolean isMacConnected();

        BleClipboardServer ble();

        byte[] buildNotifConfigCbor();

        void handleNotifSubscription(boolean hasSubscribers);

        void handleNotifCommand(byte opcode, byte[] cborBody);
    }

    private final Context context;
    private final ExecutorService ioExecutor;
    private final Host host;

    private UsageTracker usageTracker;
    private DeviceTelemetryMonitor telemetryMonitor;

    public TelemetryController(Context context, ExecutorService ioExecutor, Host host) {
        this.context = context;
        this.ioExecutor = ioExecutor;
        this.host = host;
    }

    public UsageTracker usageTracker() {
        return usageTracker;
    }

    public DeviceTelemetryMonitor monitor() {
        return telemetryMonitor;
    }

    public void init() {
        usageTracker = new UsageTracker(context);
        telemetryMonitor = new DeviceTelemetryMonitor(context);
        telemetryMonitor.setHeavyExecutor(ioExecutor);
        telemetryMonitor.setListener(payload -> {
            BleClipboardServer ble = host.ble();
            if (ble != null) {
                ble.notifyTelemetry(payload);
            }
        });
        BleClipboardServer ble = host.ble();
        if (ble == null) return;
        ble.setTelemetryProvider(() -> telemetryMonitor.toCborBytes());
        ble.setTelemetrySubscriptionListener(device -> ServiceIo.runOnIo(ioExecutor, () -> {
            if (telemetryMonitor != null) {
                telemetryMonitor.emitForSubscriber();
            }
        }));
        ble.setNotifConfigProvider(host::buildNotifConfigCbor);
        ble.setNotifSubscriptionListener(host::handleNotifSubscription);
        ble.setNotifCommandListener((device, opcode, body) -> host.handleNotifCommand(opcode, body));
    }

    public void onDeviceNotificationsChanged() {
        if (host.isMacConnected() && telemetryMonitor != null) {
            telemetryMonitor.notifyNotificationsChanged();
        }
    }

    public void stop() {
        if (telemetryMonitor != null) telemetryMonitor.stop();
        if (usageTracker != null) usageTracker.flushStatsIfDirty();
    }
}
