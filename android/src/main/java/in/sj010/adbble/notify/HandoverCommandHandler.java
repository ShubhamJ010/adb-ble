package in.sj010.adbble.notify;

import in.sj010.adbble.service.AdbBleService;

import java.util.Map;
import java.util.concurrent.ExecutorService;

/** Handles CB06 stream, media, Mac name and Mac share handover commands. */
final class HandoverCommandHandler {
    private final NotificationCommandRouter.Host host;
    private final ExecutorService handoverExecutor;

    HandoverCommandHandler(NotificationCommandRouter.Host host, ExecutorService handoverExecutor) {
        this.host = host;
        this.handoverExecutor = handoverExecutor;
    }

    boolean handle(byte opcode, Map<String, Object> map) {
        HandoverNotifications handover = host.handoverNotifications();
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
                urlStr, title, mimeStr, posSec, host.macDeviceName()));
    }

    private void handleMacMedia(Map<String, Object> map) {
        MacMediaNotifier media = host.macMediaNotifier();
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
                    title, artist, playing, pos, dur, host.macDeviceName()));
        }
    }

    private void handleMacName(Map<String, Object> map) {
        Object name = map.get("name");
        if (name != null) host.setMacDeviceName(String.valueOf(name));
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
