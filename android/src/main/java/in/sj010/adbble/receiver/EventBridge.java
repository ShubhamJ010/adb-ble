package in.sj010.adbble.receiver;

import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.util.Log;

import in.sj010.adbble.protocol.CborCodec;
import in.sj010.adbble.service.AdbBleService;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.regex.Pattern;

/**
 * Stateless generic event bridge over existing CB06 (ADR-019).
 * Config is pushed from the Mac over CB06 0x06 and cached in memory so
 * {@code onReceive()} performs zero disk I/O per event.
 */
public final class EventBridge {
    public static final String ACTION_EVENT_EMIT = "in.sj010.adbble.EVENT_EMIT";
    public static final String ACTION_EVENT_RECEIVED = "in.sj010.adbble.EVENT_RECEIVED";

    public static final String EXTRA_TOKEN = "token";
    public static final String EXTRA_TOPIC = "topic";
    public static final String EXTRA_PAYLOAD = "payload";

    public static final byte OP_EVENT_TO_MAC = 0x10;
    public static final byte OP_EVENT_FROM_MAC = 0x1D;

    public static final int MAX_PAYLOAD_BYTES = 2048;

    private static final String PREFS = "adbble_prefs";
    private static final String KEY_ENABLED = "event_bridge_enabled";
    private static final String KEY_TOKEN = "event_bridge_token";
    private static final String KEY_TARGET_PKG = "event_bridge_target_pkg";

    private static final Pattern TOPIC_PATTERN =
            Pattern.compile("^[a-z0-9][a-z0-9._-]{0,63}$");

    private static volatile boolean loaded;
    private static volatile boolean enabled;
    private static volatile String token = "";
    private static volatile String targetPkg = "";

    private static final EventBridgeCoalescer COALESCER =
            new EventBridgeCoalescer((topic, payload) -> {
                AdbBleService svc = AdbBleService.getInstance();
                if (svc != null && enabled) {
                    sendFrame(svc, topic, payload);
                }
            });

    private EventBridge() {}

    public static void ensureLoaded(Context context) {
        if (loaded) return;
        synchronized (EventBridge.class) {
            if (loaded) return;
            SharedPreferences p = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
            enabled = p.getBoolean(KEY_ENABLED, false);
            token = p.getString(KEY_TOKEN, "");
            targetPkg = p.getString(KEY_TARGET_PKG, "");
            loaded = true;
        }
    }

    public static void applyMacConfig(Context context, Map<String, Object> map) {
        ensureLoaded(context);
        boolean changed = false;
        SharedPreferences.Editor editor = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit();
        if (map.get("eventEnabled") instanceof Boolean) {
            enabled = (Boolean) map.get("eventEnabled");
            editor.putBoolean(KEY_ENABLED, enabled);
            changed = true;
        }
        if (map.get("eventToken") instanceof String) {
            token = (String) map.get("eventToken");
            editor.putString(KEY_TOKEN, token);
            changed = true;
        }
        if (map.get("eventTargetPkg") instanceof String) {
            targetPkg = ((String) map.get("eventTargetPkg")).trim();
            editor.putString(KEY_TARGET_PKG, targetPkg);
            changed = true;
        }
        if (changed) {
            editor.apply();
            if (!enabled) {
                COALESCER.clear();
            }
        }
    }

    public static boolean isValidTopic(String topic) {
        return topic != null && TOPIC_PATTERN.matcher(topic).matches();
    }

    public static boolean matchesToken(String expected, String candidate) {
        if (expected == null || expected.isEmpty() || candidate == null || candidate.isEmpty()) {
            return false;
        }
        return MessageDigest.isEqual(
                expected.getBytes(StandardCharsets.UTF_8),
                candidate.getBytes(StandardCharsets.UTF_8)
        );
    }

    /**
     * Gate and send (or latest-wins coalesce) an inbound EVENT_EMIT broadcast.
     * Returns a compact non-secret JSON ack suitable for {@code setResultData()}.
     */
    public static String handleEmit(Context context, String suppliedToken, String topic, String payload) {
        ensureLoaded(context);
        if (!enabled) return "{\"ok\":false,\"error\":\"disabled\"}";
        if (!matchesToken(token, suppliedToken)) return "{\"ok\":false,\"error\":\"bad_token\"}";
        if (!isValidTopic(topic)) return "{\"ok\":false,\"error\":\"invalid_topic\"}";
        if (payload != null && payload.getBytes(StandardCharsets.UTF_8).length > MAX_PAYLOAD_BYTES) {
            return "{\"ok\":false,\"error\":\"payload_too_large\"}";
        }
        AdbBleService svc = AdbBleService.getInstance();
        if (svc == null) return "{\"ok\":false,\"error\":\"ble_disconnected\"}";

        if (COALESCER.tryCoalesce(topic, payload)) {
            return "{\"ok\":true,\"connected\":true,\"coalesced\":true}";
        }
        sendFrame(svc, topic, payload);
        return "{\"ok\":true,\"connected\":true,\"coalesced\":false}";
    }

    /** Handles an outbound CB06 0x1D event frame from the Mac and broadcasts EVENT_RECEIVED. */
    public static void handleFromMac(Context context, Map<String, Object> map) {
        ensureLoaded(context);
        if (!enabled || map == null) return;
        Object topicObj = map.get("t");
        if (!(topicObj instanceof String) || !isValidTopic((String) topicObj)) return;
        Object dataObj = map.get("d");
        String payload = dataObj instanceof String ? (String) dataObj : null;

        Intent out = new Intent(ACTION_EVENT_RECEIVED);
        out.putExtra(EXTRA_TOPIC, (String) topicObj);
        if (payload != null) out.putExtra(EXTRA_PAYLOAD, payload);
        String pkg = targetPkg;
        if (pkg != null && !pkg.isEmpty()) out.setPackage(pkg);
        // Never include eventToken in outbound broadcasts.
        context.sendBroadcast(out);
    }

    private static void sendFrame(AdbBleService svc, String topic, String payload) {
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("t", topic);
        if (payload != null && !payload.isEmpty()) body.put("d", payload);
        try {
            svc.sendNotifFrameToMac(CborCodec.encodeFrame(OP_EVENT_TO_MAC, body));
        } catch (Exception e) {
            Log.w(AdbBleService.TAG, "EventBridge encode/send failed: " + e.getMessage());
        }
    }
}
