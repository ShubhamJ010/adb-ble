package in.sj010.adbble.transfer;

import in.sj010.adbble.FileOps;

import android.content.Context;
import android.content.SharedPreferences;

import java.security.SecureRandom;

/**
 * Per-install bearer token for the LAN HTTP endpoints.
 *
 * Ports are ephemeral but guessable on a shared network, so every request has to
 * carry this token; the Mac learns it once over the authenticated BLE link.
 */
public final class HttpAuth {
    public static final String HEADER = "X-Phone-Token";

    private static final String PREFS = "adb_ble_auth";
    private static final String KEY = "http_token";
    private static final int TOKEN_BYTES = 16;

    private static final SecureRandom RANDOM = new SecureRandom();
    private static volatile String cached;

    private HttpAuth() {}

    /** Returns the token, generating and persisting it on first use. */
    public static String token(Context context) {
        String token = cached;
        if (token != null) return token;
        synchronized (HttpAuth.class) {
            if (cached != null) return cached;
            SharedPreferences prefs = context.getApplicationContext()
                    .getSharedPreferences(PREFS, Context.MODE_PRIVATE);
            token = prefs.getString(KEY, null);
            if (token == null || token.length() < TOKEN_BYTES * 2) {
                byte[] raw = new byte[TOKEN_BYTES];
                RANDOM.nextBytes(raw);
                token = hex(raw);
                prefs.edit().putString(KEY, token).apply();
            }
            cached = token;
            return token;
        }
    }

    private static String hex(byte[] bytes) {
        StringBuilder sb = new StringBuilder(bytes.length * 2);
        for (byte b : bytes) {
            sb.append(Character.forDigit((b >> 4) & 0x0F, 16));
            sb.append(Character.forDigit(b & 0x0F, 16));
        }
        return sb.toString();
    }

    /** Constant-time comparison so a LAN peer cannot probe the token byte by byte. */
    public static boolean matches(String expected, String provided) {
        if (expected == null || expected.isEmpty() || provided == null) return false;
        byte[] a = expected.getBytes(java.nio.charset.StandardCharsets.UTF_8);
        byte[] b = provided.getBytes(java.nio.charset.StandardCharsets.UTF_8);
        if (a.length != b.length) return false;
        int diff = 0;
        for (int i = 0; i < a.length; i++) diff |= a[i] ^ b[i];
        return diff == 0;
    }
}
