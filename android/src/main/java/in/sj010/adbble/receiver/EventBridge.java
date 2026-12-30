package in.sj010.adbble.receiver;

import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.os.Handler;
import android.os.Looper;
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
    public static final long RATE_LIMIT_MS = 1000L;
    private static final int MAX_TRACKED_TOPICS = 16;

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

    private static final Object RATE_LOCK = new Object();
    private static final LinkedHashMap<String, Long> LAST_SENT_MS = new LinkedHashMap<>();
    private static final LinkedHashMap<String, String> PENDING_PAYLOAD = new LinkedHashMap<>();
    private static final Handler MAIN_HANDLER = new Handler(Looper.getMainLooper());
    private static Runnable pendingFlush;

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
                clearPending();
            }
        }
    }

    public static boolean isEnabled(Context context) {
        ensureLoaded(context);
        return enabled;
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

    public static String currentToken() {
        return token;
    }

    /**
     * Gate and send (or latest-wins coalesce) an inbound EVENT_EMIT broadcast.
     * Returns a compact non-secret JSON ack suitable for {@code setResultData()}.
     */
    public static String handleEmit(Context context, String suppliedToken, String topic, String payload) {
        ensureLoaded(context);
        if (!enabled) {
            return "{\"ok\":false,\"error\":\"disabled\"}";
        }
        if (!matchesToken(token, suppliedToken)) {
            return "{\"ok\":false,\"error\":\"bad_token\"}";
        }
        if (!isValidTopic(topic)) {
            return "{\"ok\":false,\"error\":\"invalid_topic\"}";
        }
        if (payload != null && payload.getBytes(StandardCharsets.UTF_8).length > MAX_PAYLOAD_BYTES) {
            return "{\"ok\":false,\"error\":\"payload_too_large\"}";
        }
        AdbBleService svc = AdbBleService.getInstance();
        if (svc == null) {
            return "{\"ok\":false,\"error\":\"ble_disconnected\"}";
        }

        long now = System.currentTimeMillis();
        long delayMs = 0L;
        synchronized (RATE_LOCK) {
            Long last = LAST_SENT_MS.get(topic);
            if (last != null && (now - last) < RATE_LIMIT_MS) {
                // Latest-wins 1-slot coalesce per topic so rapid bursts keep the final state.
                if (PENDING_PAYLOAD.size() >= MAX_TRACKED_TOPICS && !PENDING_PAYLOAD.containsKey(topic)) {
                    String oldest = PENDING_PAYLOAD.keySet().iterator().next();
                    PENDING_PAYLOAD.remove(oldest);
                }
                PENDING_PAYLOAD.put(topic, payload == null ? "" : payload);
                delayMs = RATE_LIMIT_MS - (now - last);
                scheduleFlushLocked(delayMs);
            } else {
                recordSentLocked(topic, now);
                PENDING_PAYLOAD.remove(topic);
            }
        }
        if (delayMs > 0L) {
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
        String topic = (String) topicObj;
        Object dataObj = map.get("d");
        String payload = dataObj instanceof String ? (String) dataObj : null;

        Intent out = new Intent(ACTION_EVENT_RECEIVED);
        out.putExtra(EXTRA_TOPIC, topic);
        if (payload != null) {
            out.putExtra(EXTRA_PAYLOAD, payload);
        }
        String pkg = targetPkg;
        if (pkg != null && !pkg.isEmpty()) {
            out.setPackage(pkg);
        }
        // Never include eventToken in outbound broadcasts.
        context.sendBroadcast(out);
    }

    private static void sendFrame(AdbBleService svc, String topic, String payload) {
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("t", topic);
        if (payload != null && !payload.isEmpty()) {
            body.put("d", payload);
        }
        try {
            byte[] frame = CborCodec.encodeFrame(OP_EVENT_TO_MAC, body);
            svc.sendNotifFrameToMac(frame);
        } catch (Exception e) {
            Log.w(AdbBleService.TAG, "EventBridge encode/send failed: " + e.getMessage());
        }
    }

    private static void recordSentLocked(String topic, long now) {
        if (LAST_SENT_MS.size() >= MAX_TRACKED_TOPICS && !LAST_SENT_MS.containsKey(topic)) {
            String oldest = LAST_SENT_MS.keySet().iterator().next();
            LAST_SENT_MS.remove(oldest);
        }
        LAST_SENT_MS.remove(topic);
        LAST_SENT_MS.put(topic, now);
    }

    private static void scheduleFlushLocked(long delayMs) {
        if (pendingFlush != null) return;
        pendingFlush = () -> flushPending();
        MAIN_HANDLER.postDelayed(pendingFlush, Math.max(50L, delayMs));
    }

    private static void flushPending() {
        Map<String, String> ready = new LinkedHashMap<>();
        long nextDelay = 0L;
        long now = System.currentTimeMillis();
        synchronized (RATE_LOCK) {
            pendingFlush = null;
            if (PENDING_PAYLOAD.isEmpty() || !enabled) {
                PENDING_PAYLOAD.clear();
                return;
            }
            java.util.Iterator<Map.Entry<String, String>> it = PENDING_PAYLOAD.entrySet().iterator();
            while (it.hasNext()) {
                Map.Entry<String, String> entry = it.next();
                String topic = entry.getKey();
                Long last = LAST_SENT_MS.get(topic);
                if (last == null || (now - last) >= RATE_LIMIT_MS) {
                    ready.put(topic, entry.getValue());
                    recordSentLocked(topic, now);
                    it.remove();
                } else {
                    long rem = RATE_LIMIT_MS - (now - last);
                    if (nextDelay == 0L || rem < nextDelay) nextDelay = rem;
                }
            }
            if (nextDelay > 0L) {
                scheduleFlushLocked(nextDelay);
            }
        }
        AdbBleService svc = AdbBleService.getInstance();
        if (svc == null) return;
        for (Map.Entry<String, String> entry : ready.entrySet()) {
            String payload = entry.getValue().isEmpty() ? null : entry.getValue();
            sendFrame(svc, entry.getKey(), payload);
        }
    }

    private static void clearPending() {
        synchronized (RATE_LOCK) {
            PENDING_PAYLOAD.clear();
            if (pendingFlush != null) {
                MAIN_HANDLER.removeCallbacks(pendingFlush);
                pendingFlush = null;
            }
        }
    }
}
