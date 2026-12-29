package in.sj010.adbble.ble;

import in.sj010.adbble.transfer.HttpAuth;

import android.bluetooth.BluetoothDevice;
import android.util.Log;

import java.nio.charset.StandardCharsets;

abstract class BleClipboardServerFrames extends BleClipboardServerGattCallbacks {
    /**
     * Sends a CB06 notification frame to all subscribed Mac devices, automatically
     * splitting into 4-byte-header chunks when larger than the device's ATT MTU.
     */
    public synchronized void sendNotifFrame(byte[] frame) {
        if (gattServer == null || charNotif == null || subscribedNotifDevices.isEmpty() || frame == null || frame.length == 0) {
            return;
        }
        for (BluetoothDevice device : subscribedNotifDevices) {
            int maxAtt = maxAttPayloadBytes(device);
            if (frame.length <= maxAtt) {
                sendSingleNotifPacket(device, frame);
            } else {
                int chunkDataMax = Math.max(16, maxAtt - 4);
                int total = (frame.length + chunkDataMax - 1) / chunkDataMax;
                if (total > 250) {
                    Log.w(TAG, "CB06 frame too large (" + frame.length + " bytes), dropping");
                    continue;
                }
                int seq = (notifChunkSeq++) & 0xFF;
                for (int idx = 0; idx < total; idx++) {
                    int start = idx * chunkDataMax;
                    int end = Math.min(frame.length, start + chunkDataMax);
                    byte[] pkt = new byte[4 + (end - start)];
                    pkt[0] = (byte) 0x80;
                    pkt[1] = (byte) seq;
                    pkt[2] = (byte) idx;
                    pkt[3] = (byte) total;
                    System.arraycopy(frame, start, pkt, 4, end - start);
                    sendSingleNotifPacket(device, pkt);
                }
            }
        }
    }
    public synchronized void notifyTelemetry(byte[] payload) {
        if (gattServer == null || charTelemetry == null || subscribedTelemetryDevices.isEmpty() || payload == null) {
            return;
        }
        for (BluetoothDevice device : subscribedTelemetryDevices) {
            int max = maxAttPayloadBytes(device);
            if (payload.length <= max) {
                notifyCharacteristic(device, charTelemetry, payload);
                continue;
            }
            int chunkSize = Math.max(1, max - 4);
            int total = (payload.length + chunkSize - 1) / chunkSize;
            if (total > 255) {
                Log.w(TAG, "CB07 telemetry too large (" + payload.length + " bytes, " + total + " chunks), dropping");
                continue;
            }
            byte seq = (byte) (telemetryChunkSeq++ & 0xFF);
            for (int i = 0; i < total; i++) {
                int start = i * chunkSize;
                int end = Math.min(payload.length, start + chunkSize);
                byte[] pkt = new byte[4 + (end - start)];
                pkt[0] = (byte) 0x80;
                pkt[1] = seq;
                pkt[2] = (byte) i;
                pkt[3] = (byte) total;
                System.arraycopy(payload, start, pkt, 4, end - start);
                if (!notifyCharacteristic(device, charTelemetry, pkt)) {
                    Log.w(TAG, "CB07 telemetry chunk " + (i + 1) + "/" + total + " rejected; dropping payload");
                    break;
                }
            }
        }
    }
    public synchronized void notifyAdbResult(byte status, int port, String ip) {
        lastAdbStatus = status;
        lastAdbPort = port;
        lastAdbIp = ip != null ? ip : "0.0.0.0";
        if (gattServer == null || charControl == null || subscribedControlDevices.isEmpty()) {
            return;
        }

        byte[] payload = buildAdbControlPayload(status, port, lastAdbIp);
        notifySubscribers(subscribedControlDevices, charControl, payload);
        Log.i(TAG, "Notified ADB state (status=" + status + ", ip=" + lastAdbIp + ", port=" + port + ")");
    }
    /**
     * Storage endpoint reply: [0x08][port 2B BE][IPv4 4B][token UTF-8].
     * Port 0 tells the Mac the Android could not open the file server.
     */
    public synchronized void notifyFsResult(int port, String ip) {
        if (gattServer == null || charControl == null) return;
        byte[] token = HttpAuth.token(context).getBytes(java.nio.charset.StandardCharsets.UTF_8);
        byte[] payload = new byte[7 + token.length];
        payload[0] = 0x08;
        payload[1] = (byte) ((port >> 8) & 0xFF);
        payload[2] = (byte) (port & 0xFF);
        try {
            byte[] addr = java.net.InetAddress.getByName(ip != null ? ip : "0.0.0.0").getAddress();
            if (addr.length == 4) System.arraycopy(addr, 0, payload, 3, 4);
        } catch (Exception ignored) {
        }
        System.arraycopy(token, 0, payload, 7, token.length);
        notifySubscribers(subscribedControlDevices, charControl, payload);
        Log.i(TAG, "Notified storage endpoint (port=" + port + ", ip=" + ip + ")");
    }
    /**
     * ADR-008: `[0x0A][count]` on CB04. Pushed when the slot changes and as a
     * reply to the Mac's 0x0A request, so a reconnect learns about a waiting
     * share without the Android polling anything.
     */
    public synchronized void notifyShareAvailable(int count) {
        if (gattServer == null || charControl == null) return;
        byte[] payload = new byte[]{0x0A, (byte) Math.max(0, Math.min(255, count))};
        notifySubscribers(subscribedControlDevices, charControl, payload);
        Log.i(TAG, "Notified share manifest (count=" + count + ")");
    }
}
