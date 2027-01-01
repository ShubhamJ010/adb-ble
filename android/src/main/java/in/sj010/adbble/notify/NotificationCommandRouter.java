package in.sj010.adbble.notify;

import in.sj010.adbble.ble.BleAdbServer;
import in.sj010.adbble.clipboard.ClipboardHistory;
import in.sj010.adbble.protocol.CborCodec;
import in.sj010.adbble.receiver.EventBridge;
import in.sj010.adbble.service.AdbBleService;
import in.sj010.adbble.usage.DeviceTelemetryMonitor;
import in.sj010.adbble.usage.UsageTracker;

import android.content.Context;
import android.util.Log;

import java.util.Map;
import java.util.concurrent.ExecutorService;

/** Handles CB06 notification/app/handover commands from the Mac. */
public final class NotificationCommandRouter {
    /** Narrow dependency surface required by CB06 command routing. */
    public interface Host {
        UsageTracker usageTracker();

        DeviceTelemetryMonitor telemetryMonitor();

        ClipboardHistory history();

        void clearHistoryAsync();

        void broadcastNotifConfig();

        void grantNotifAndUsagePermissions();

        void setNotifForwardingRequested(boolean requested);

        void applyForwardingGate(boolean listenerConnected);

        String macDeviceName();

        void setMacDeviceName(String name);

        HandoverNotifications handoverNotifications();

        MacMediaNotifier macMediaNotifier();

        BleAdbServer bleServer();
    }

    final Host host;
    private final Context context;
    private final ExecutorService ioExecutor;
    private final HandoverCommandHandler handover;
    private final ForwarderConfigApplier forwarderConfig;

    public NotificationCommandRouter(Context context, ExecutorService ioExecutor,
                                     ExecutorService handoverExecutor, Host host) {
        this.context = context;
        this.ioExecutor = ioExecutor;
        this.host = host;
        this.handover = new HandoverCommandHandler(host, handoverExecutor);
        this.forwarderConfig = new ForwarderConfigApplier(context, host);
    }

    public void handleNotifCommand(byte opcode, byte[] cborBody) {
        Map<String, Object> map = cborBody != null && cborBody.length > 0 ? CborCodec.decodeMap(cborBody) : null;
        if (handleTopAppsCommand(opcode, map)) return;
        if (handover.handle(opcode, map)) return;
        NotificationForwarder nf = NotificationForwarder.getInstance();
        if (nf != null) {
            nf.handleCommandFromMac(opcode, map);
        }
    }

    private boolean handleTopAppsCommand(byte opcode, Map<String, Object> map) {
        switch (opcode) {
            case 0x03:
                refreshTopAppsCommand();
                return true;
            case 0x04:
                if (map == null) return false;
                resetAppStatsCommand(map);
                return true;
            case 0x05:
                if (map == null) return false;
                setAppPinnedCommand(map);
                return true;
            case 0x06:
                if (map == null) return false;
                forwarderConfig.apply(map);
                return true;
            case 0x14:
                host.grantNotifAndUsagePermissions();
                return true;
            case 0x15:
                clearActiveNotificationsCommand();
                return true;
            case 0x16:
                reportScreenStateCommand();
                return true;
            case EventBridge.OP_EVENT_FROM_MAC:
                EventBridge.handleFromMac(context, map);
                return true;
            default:
                return false;
        }
    }

    private void refreshTopAppsCommand() {
        UsageTracker usage = host.usageTracker();
        if (usage != null) {
            usage.refreshNow();
        }
        DeviceTelemetryMonitor monitor = host.telemetryMonitor();
        if (monitor != null) {
            ioExecutor.execute(monitor::forceRefreshForegroundApp);
        }
        host.broadcastNotifConfig();
    }

    private void resetAppStatsCommand(Map<String, Object> map) {
        Object hObj = map.get("h");
        UsageTracker usage = host.usageTracker();
        if (hObj instanceof Number && usage != null) {
            usage.resetAppStats(((Number) hObj).intValue());
            host.broadcastNotifConfig();
        }
    }

    private void setAppPinnedCommand(Map<String, Object> map) {
        Object pkgObj = map.get("pkg");
        Object hObj = map.get("h");
        Object pinObj = map.get("pin");
        UsageTracker usage = host.usageTracker();
        if (!(pinObj instanceof Boolean) || usage == null) return;
        boolean pin = (Boolean) pinObj;
        if (pkgObj instanceof String && !((String) pkgObj).isEmpty()) {
            usage.setPackagePinned((String) pkgObj, pin);
            host.broadcastNotifConfig();
        } else if (hObj instanceof Number) {
            usage.setAppPinned(((Number) hObj).intValue(), pin);
            host.broadcastNotifConfig();
        }
    }

    private void clearActiveNotificationsCommand() {
        NotificationForwarder nf = NotificationForwarder.getInstance();
        if (nf == null || !nf.cancelAllActiveNotifications()) {
            Log.w(AdbBleService.TAG, "Clear notifications request could not be completed");
        }
    }

    private void reportScreenStateCommand() {
        NotificationForwarder nf = NotificationForwarder.getInstance();
        if (nf != null) {
            nf.emitCurrentScreenState();
        }
    }
}
