package in.sj010.adbble.service;

import in.sj010.adbble.notify.NotificationForwarder;

import android.util.Log;

import rikka.shizuku.Shizuku;

abstract class AdbBleServiceAppCommands extends AdbBleServiceClipRequest {
    boolean handleTopAppsCommand(byte opcode, java.util.Map<String, Object> map) {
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
                grantNotifAndUsagePermissions();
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
        if (usageTracker != null) {
            usageTracker.refreshNow();
        }
        if (telemetryMonitor != null) {
            ioExecutor.execute(telemetryMonitor::forceRefreshForegroundApp);
        }
        broadcastNotifConfig();
    }
    private void resetAppStatsCommand(java.util.Map<String, Object> map) {
        Object hObj = map.get("h");
        if (hObj instanceof Number && usageTracker != null) {
            usageTracker.resetAppStats(((Number) hObj).intValue());
            broadcastNotifConfig();
        }
    }
    private void setAppPinnedCommand(java.util.Map<String, Object> map) {
        Object pkgObj = map.get("pkg");
        Object hObj = map.get("h");
        Object pinObj = map.get("pin");
        if (!(pinObj instanceof Boolean) || usageTracker == null) return;
        boolean pin = (Boolean) pinObj;
        if (pkgObj instanceof String && !((String) pkgObj).isEmpty()) {
            usageTracker.setPackagePinned((String) pkgObj, pin);
            broadcastNotifConfig();
        } else if (hObj instanceof Number) {
            usageTracker.setAppPinned(((Number) hObj).intValue(), pin);
            broadcastNotifConfig();
        }
    }
    private void clearActiveNotificationsCommand() {
        NotificationForwarder nf = NotificationForwarder.getInstance();
        if (nf == null || !nf.cancelAllActiveNotifications()) {
            Log.w(TAG, "Clear notifications request could not be completed");
        }
    }
    private void reportScreenStateCommand() {
        NotificationForwarder nf = NotificationForwarder.getInstance();
        if (nf != null) {
            nf.emitCurrentScreenState();
        }
    }
    boolean handleHandoverCommand(byte opcode, java.util.Map<String, Object> map) {
        if (opcode == NOTIF_OP_STREAM_OFFER) {
            if (map != null) handleStreamOffer(map);
            return map != null;
        }
        if (opcode == NOTIF_OP_STREAM_CANCEL) {
            if (handoverNotifications != null) {
                handoverExecutor.execute(() -> handoverNotifications.cancelStream());
            }
            return true;
        }
        if (opcode == NOTIF_OP_MAC_MEDIA) {
            handleMacMedia(map);
            return true;
        }
        if (opcode == NOTIF_OP_MAC_NAME) {
            if (map != null) handleMacName(map);
            return map != null;
        }
        if (opcode == NOTIF_OP_MAC_SHARE) {
            if (map != null) handleMacShare(map);
            return map != null;
        }
        return false;
    }
    private void handleStreamOffer(java.util.Map<String, Object> map) {
        Object url = map.get("url");
        if (url == null || handoverNotifications == null) return;
        Object pos = map.get("pos");
        long posSec = pos instanceof Number ? ((Number) pos).longValue() : 0;
        Object mime = map.get("mime");
        String title = map.get("title") != null ? String.valueOf(map.get("title")) : null;
        String mimeStr = mime != null ? String.valueOf(mime) : null;
        String urlStr = String.valueOf(url);
        // Off the BLE binder thread: posting may hit Shizuku/internet checks.
        handoverExecutor.execute(() -> handoverNotifications.postStream(
                urlStr, title, mimeStr, posSec, macDeviceName));
    }
    private void handleMacMedia(java.util.Map<String, Object> map) {
        if (Boolean.TRUE.equals(map == null ? null : map.get("clear"))) {
            if (macMediaNotifier != null) {
                handoverExecutor.execute(() -> macMediaNotifier.cancel());
            }
        } else if (map != null && macMediaNotifier != null) {
            long pos = map.get("pos") instanceof Number ? ((Number) map.get("pos")).longValue() : 0;
            long dur = map.get("dur") instanceof Number ? ((Number) map.get("dur")).longValue() : 0;
            String title = map.get("track") != null ? String.valueOf(map.get("track")) : null;
            String artist = map.get("artist") != null ? String.valueOf(map.get("artist")) : null;
            boolean playing = Boolean.TRUE.equals(map.get("playing"));
            handoverExecutor.execute(() -> macMediaNotifier.post(
                    title, artist, playing, pos, dur, macDeviceName));
        }
    }
    private void handleMacName(java.util.Map<String, Object> map) {
        Object name = map.get("name");
        if (name != null) setMacDeviceName(String.valueOf(name));
    }
    private void handleMacShare(java.util.Map<String, Object> map) {
        Object ip = map.get("ip");
        Object port = map.get("port");
        Object user = map.get("user");
        Object pass = map.get("pass");
        if (handoverNotifications == null || ip == null || !(port instanceof Number)) return;
        String ipStr = String.valueOf(ip);
        int portNum = ((Number) port).intValue();
        String userStr = user != null ? String.valueOf(user) : "adbble";
        String passStr = pass != null ? String.valueOf(pass) : "";
        handoverExecutor.execute(() -> handoverNotifications.postMacShare(
                ipStr, portNum, userStr, passStr));
    }
}
