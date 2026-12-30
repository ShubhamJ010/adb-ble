package in.sj010.adbble.ble;

import in.sj010.adbble.service.AdbBleService;

import android.content.SharedPreferences;
import android.util.Log;

/** Owns pair token storage and Mac authorization state. */
public final class LinkPairing {
    volatile boolean macPaired = false;
    volatile String storedPairToken = null;
    volatile byte[] storedPairTokenBytes = null;
    volatile byte[] pendingPairProof = null;

    public String storedPairToken() {
        return storedPairToken;
    }

    public byte[] pendingPairProof() {
        return pendingPairProof;
    }

    public void storePairToken(String token, byte[] tokenBytes) {
        storedPairToken = token;
        storedPairTokenBytes = tokenBytes;
    }

    public void setMacPaired(boolean paired) {
        macPaired = paired;
    }

    public boolean isMacAuthorized() {
        return macPaired;
    }

    void reset() {
        macPaired = false;
        pendingPairProof = null;
    }

    void loadPairToken(SharedPreferences prefs) {
        String savedToken = prefs.getString(AdbBleService.KEY_PAIR_TOKEN, null);
        if (savedToken != null && savedToken.matches(AdbBleService.PAIR_TOKEN_PATTERN)) {
            storedPairToken = savedToken;
            storedPairTokenBytes = hexToBytes(savedToken);
        }
    }

    public void verifyPairToken(byte[] payload) {
        byte[] received = new byte[payload.length - 1];
        System.arraycopy(payload, 1, received, 0, received.length);
        // Remember the proof for this connection so an in-flight ADB write
        // that lands right after 0x07 still pairs without requiring a reconnect.
        pendingPairProof = received;
        byte[] expected = storedPairTokenBytes;
        if (expected == null) {
            Log.w(AdbBleService.TAG, "Pair proof staged: no token stored on this Android yet");
            return;
        }
        macPaired = java.security.MessageDigest.isEqual(expected, received);
        Log.i(AdbBleService.TAG, macPaired ? "Mac paired" : "Pair token rejected");
    }

    public static byte[] hexToBytes(String hex) {
        if (hex == null || hex.length() % 2 != 0) return null;
        byte[] out = new byte[hex.length() / 2];
        for (int i = 0; i < out.length; i++) {
            int hi = Character.digit(hex.charAt(i * 2), 16);
            int lo = Character.digit(hex.charAt(i * 2 + 1), 16);
            if (hi < 0 || lo < 0) return null;
            out[i] = (byte) ((hi << 4) | lo);
        }
        return out;
    }
}
