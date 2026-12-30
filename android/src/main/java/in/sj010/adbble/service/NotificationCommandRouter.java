package in.sj010.adbble.service;

import in.sj010.adbble.ble.BleAdbSettings;
import in.sj010.adbble.clipboard.ClipboardHistory;
import in.sj010.adbble.notify.HandoverNotifications;
import in.sj010.adbble.notify.MacMediaNotifier;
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

    private LinkController link;
    private ClipboardController clipboard;
    private EndpointController endpoint;
    private TelemetryController telemetry;
    private SystemController system;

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
    }

    void handleNotifCommand(byte opcode, byte[] cborBody) {
        Map<String, Object> map = cborBody != null && cborBody.length > 0 ? CborCodec.decodeMap(cborBody) : null;
        if (handleTopAppsCommand(opcode, map)) return;
        if (handleHandoverCommand(opcode, map)) return;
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
                applyForwarderConfig(map);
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

    private void applyForwarderConfig(Map<String, Object> map) {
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

    private boolean handleHandoverCommand(byte opcode, Map<String, Object> map) {
        HandoverNotifications handover = system.handoverNotifications();
        if (opcode == AdbBleService.NOTIF_OP_STREAM_OFFER) {
            if (map != null) handleStreamOffer(map, handover);
            return map != null;
        }
        if (opcode == AdbBleService.NOTIF_OP_STREAM_CANCEL) {
            if (handover != null) {
                handoverExecutor.execute(handover::cancelStream);
            }
            return true;
        }
        if (opcode == AdbBleService.NOTIF_OP_MAC_MEDIA) {
            handleMacMedia(map);
            return true;
        }
        if (opcode == AdbBleService.NOTIF_OP_MAC_NAME) {
            if (map != null) handleMacName(map);
            return map != null;
        }
        if (opcode == AdbBleService.NOTIF_OP_MAC_SHARE) {
            if (map != null) handleMacShare(map, handover);
            return map != null;
        }
        return false;
    }

    private void handleStreamOffer(Map<String, Object> map, HandoverNotifications handover) {
        Object url = map.get("url");
        if (url == null || handover == null) return;
        Object pos = map.get("pos");
        long posSec = pos instanceof Number ? ((Number) pos).longValue() : 0;
        Object mime = map.get("mime");
        String title = map.get("title") != null ? String.valueOf(map.get("title")) : null;
        String mimeStr = mime != null ? String.valueOf(mime) : null;
        String urlStr = String.valueOf(url);
        // Off the BLE binder thread: posting may hit Shizuku/internet checks.
        handoverExecutor.execute(() -> handover.postStream(
                urlStr, title, mimeStr, posSec, link.macDeviceName()));
    }

    private void handleMacMedia(Map<String, Object> map) {
        MacMediaNotifier media = system.macMediaNotifier();
        if (Boolean.TRUE.equals(map == null ? null : map.get("clear"))) {
            if (media != null) {
                handoverExecutor.execute(media::cancel);
            }
        } else if (map != null && media != null) {
            long pos = map.get("pos") instanceof Number ? ((Number) map.get("pos")).longValue() : 0;
            long dur = map.get("dur") instanceof Number ? ((Number) map.get("dur")).longValue() : 0;
            String title = map.get("track") != null ? String.valueOf(map.get("track")) : null;
            String artist = map.get("artist") != null ? String.valueOf(map.get("artist")) : null;
            boolean playing = Boolean.TRUE.equals(map.get("playing"));
            handoverExecutor.execute(() -> media.post(
                    title, artist, playing, pos, dur, link.macDeviceName()));
        }
    }

    private void handleMacName(Map<String, Object> map) {
        Object name = map.get("name");
        if (name != null) link.setMacDeviceName(String.valueOf(name));
    }

    private void handleMacShare(Map<String, Object> map, HandoverNotifications handover) {
        Object ip = map.get("ip");
        Object port = map.get("port");
        Object user = map.get("user");
        Object pass = map.get("pass");
        if (handover == null || ip == null || !(port instanceof Number)) return;
        String ipStr = String.valueOf(ip);
        int portNum = ((Number) port).intValue();
        String userStr = user != null ? String.valueOf(user) : "adbble";
        String passStr = pass != null ? String.valueOf(pass) : "";
        handoverExecutor.execute(() -> handover.postMacShare(
                ipStr, portNum, userStr, passStr));
    }
}
