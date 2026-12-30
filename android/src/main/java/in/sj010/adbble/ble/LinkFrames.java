package in.sj010.adbble.ble;

import in.sj010.adbble.protocol.CborCodec;
import in.sj010.adbble.service.AdbBleService;

import java.util.LinkedHashMap;
import java.util.Map;

/** Outbound CB06 frames from the phone to the Mac. */
public final class LinkFrames {
    private final LinkController link;

    LinkFrames(LinkController link) {
        this.link = link;
    }

    void sendNotifFrame(byte opcode, Map<String, Object> body) {
        byte[] frame = CborCodec.encodeFrame(opcode, body);
        link.handoverExecutor.execute(() -> {
            BleClipboardServer ble = link.host.ble();
            if (ble == null || !link.isMacConnected) return;
            ble.sendNotifFrame(frame);
        });
    }

    public void sendFrameToMac(byte[] frame) {
        BleClipboardServer ble = link.host.ble();
        if (ble != null) {
            ble.sendNotifFrame(frame);
        }
    }

    public void sendMacMediaCommand(String cmd) {
        if (cmd == null) return;
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("cmd", cmd);
        sendNotifFrame(AdbBleService.MSG_MAC_MEDIA_CMD, m);
    }

    public void sendStreamOpened() {
        sendNotifFrame(AdbBleService.MSG_STREAM_OPENED, new LinkedHashMap<>());
    }

    public void sendStreamDismissed() {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("dismissed", true);
        sendNotifFrame(AdbBleService.MSG_STREAM_OPENED, m);
    }
}
