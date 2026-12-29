package in.sj010.adbble.ble;

import in.sj010.adbble.transfer.HttpAuth;

import android.bluetooth.BluetoothDevice;
import android.util.Log;

import java.nio.charset.StandardCharsets;
import java.util.Set;

abstract class BleClipboardServerResults extends BleClipboardServerFrames {
    /**
     * Transfer-layer install result: `[0x0B][0x00]` or `[0x0B][0x01][error]`.
     * Trimmed to one short line so the frame stays inside one ATT notify.
     */
    public synchronized void notifyInstallResult(boolean ok, String message) {
        if (gattServer == null || charControl == null) return;
        byte[] msg = new byte[0];
        if (!ok && message != null && !message.isEmpty()) {
            String cut = message.length() > 200 ? message.substring(0, 200) : message;
            msg = cut.getBytes(java.nio.charset.StandardCharsets.UTF_8);
        }
        byte[] payload = new byte[2 + msg.length];
        payload[0] = 0x0B;
        payload[1] = (byte) (ok ? 0x00 : 0x01);
        System.arraycopy(msg, 0, payload, 2, msg.length);
        notifySubscribers(subscribedControlDevices, charControl, payload);
        Log.i(TAG, "Notified install result (ok=" + ok + ")");
    }
    public synchronized void notifyImageServerReady(BluetoothDevice targetDevice, int port, int psm) {
        if (gattServer == null || charImage == null) return;
        // [0x03][port:2B][psm:2B][http token UTF-8] so a fresh Mac can authenticate over HTTP & L2CAP at once.
        byte[] token = HttpAuth.token(context).getBytes(java.nio.charset.StandardCharsets.UTF_8);
        byte[] payload = new byte[5 + token.length];
        payload[0] = 0x03; // Action: Server Ready
        payload[1] = (byte) ((port >> 8) & 0xFF);
        payload[2] = (byte) (port & 0xFF);
        payload[3] = (byte) ((psm >> 8) & 0xFF);
        payload[4] = (byte) (psm & 0xFF);
        System.arraycopy(token, 0, payload, 5, token.length);
        Set<BluetoothDevice> targets = targetDevice != null
                ? java.util.Collections.singleton(targetDevice)
                : subscribedImageDevices;
        notifySubscribers(targets, charImage, payload);
        Log.i(TAG, "Notified image server ready (port=" + port + ", psm=" + psm + ")");
    }
}
