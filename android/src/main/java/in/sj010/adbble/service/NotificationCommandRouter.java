package in.sj010.adbble.service;

import in.sj010.adbble.notify.NotificationForwarder;
import in.sj010.adbble.protocol.CborCodec;
import in.sj010.adbble.usage.UsageTracker;

import android.content.Context;
import android.util.Log;

import java.util.Map;
import java.util.concurrent.ExecutorService;

/** Handles CB06 notification/app/handover commands from the Mac. */
final class NotificationCommandRouter {
    private final Context context;
    private final ExecutorService ioExecutor;
    private final ExecutorService handoverExecutor;

    LinkController link;
    private ClipboardController clipboard;
    private EndpointController endpoint;
    private TelemetryController telemetry;
    SystemController system;

    private HandoverCommandHandler handover;
    private ForwarderConfigApplier forwarderConfig;

    NotificationCommandRouter(Context context, ExecutorService ioExecutor,
                              ExecutorService handoverExecutor) {
        this.context = context;
        this.ioExecutor = ioExecutor;
        this.handoverExecutor = handoverExecutor;
    }

    void bind(LinkController link, ClipboardController clipboard, EndpointController endpoint,
              TelemetryController telemetry, SystemController system) {
        this.link = link;
        this.clipboard = clipboard;
        this.endpoint = endpoint;
        this.telemetry = telemetry;
        this.system = system;
        this.handover = new HandoverCommandHandler(this, handoverExecutor);
        this.forwarderConfig = new ForwarderConfigApplier(context, link, clipboard, endpoint, telemetry, system);
    }

    void handleNotifCommand(byte opcode, byte[] cborBody) {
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
                system.grantNotifAndUsagePermissions();
                return true;
            case 0x15:
                clearActiveNotificationsCommand();
                return true;
            case 0x16:
                reportScreenStateCommand();
                return true;
            default:
                return false;
        }
    }

    private void refreshTopAppsCommand() {
        UsageTracker usage = telemetry.usageTracker();
        if (usage != null) {
            usage.refreshNow();
        }
        if (telemetry.monitor() != null) {
            ioExecutor.execute(telemetry.monitor()::forceRefreshForegroundApp);
        }
        endpoint.broadcastNotifConfig();
    }

    private void resetAppStatsCommand(Map<String, Object> map) {
        Object hObj = map.get("h");
        UsageTracker usage = telemetry.usageTracker();
        if (hObj instanceof Number && usage != null) {
            usage.resetAppStats(((Number) hObj).intValue());
            endpoint.broadcastNotifConfig();
        }
    }

    private void setAppPinnedCommand(Map<String, Object> map) {
        Object pkgObj = map.get("pkg");
        Object hObj = map.get("h");
        Object pinObj = map.get("pin");
        UsageTracker usage = telemetry.usageTracker();
        if (!(pinObj instanceof Boolean) || usage == null) return;
        boolean pin = (Boolean) pinObj;
        if (pkgObj instanceof String && !((String) pkgObj).isEmpty()) {
            usage.setPackagePinned((String) pkgObj, pin);
            endpoint.broadcastNotifConfig();
        } else if (hObj instanceof Number) {
            usage.setAppPinned(((Number) hObj).intValue(), pin);
            endpoint.broadcastNotifConfig();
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
