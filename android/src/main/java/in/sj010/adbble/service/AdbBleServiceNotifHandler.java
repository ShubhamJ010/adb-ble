package in.sj010.adbble.service;

import in.sj010.adbble.notify.NotificationForwarder;
import in.sj010.adbble.protocol.CborCodec;

abstract class AdbBleServiceNotifHandler extends AdbBleServiceAppCommands {
    void handleNotifCommand(byte opcode, byte[] cborBody) {
        java.util.Map<String, Object> map = cborBody != null && cborBody.length > 0 ? CborCodec.decodeMap(cborBody) : null;
        if (handleTopAppsCommand(opcode, map)) return;
        if (handleHandoverCommand(opcode, map)) return;
        NotificationForwarder nf = NotificationForwarder.getInstance();
        if (nf != null) {
            nf.handleCommandFromMac(opcode, map);
        }
    }
}
