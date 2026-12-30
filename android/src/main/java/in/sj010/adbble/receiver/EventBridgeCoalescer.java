package in.sj010.adbble.receiver;

import android.os.Handler;
import android.os.Looper;

import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.Map;

/**
 * Per-topic 1-slot latest-wins rate limiter and burst coalescer for {@link EventBridge}.
 * Schedules a single main-looper flush only while a burst is pending (zero idle cost, no threads).
 */
final class EventBridgeCoalescer {
    interface Sink {
        void send(String topic, String payload);
    }

    static final long RATE_LIMIT_MS = 1000L;
    private static final int MAX_TRACKED_TOPICS = 16;

    private final Object lock = new Object();
    private final LinkedHashMap<String, Long> lastSentMs = new LinkedHashMap<>();
    private final LinkedHashMap<String, String> pendingPayload = new LinkedHashMap<>();
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final Sink sink;
    private Runnable pendingFlush;

    EventBridgeCoalescer(Sink sink) {
        this.sink = sink;
    }

    /** Returns true if coalesced for delayed flush, false if caller should send immediately. */
    boolean tryCoalesce(String topic, String payload) {
        long now = System.currentTimeMillis();
        synchronized (lock) {
            Long last = lastSentMs.get(topic);
            if (last != null && (now - last) < RATE_LIMIT_MS) {
                putBounded(pendingPayload, topic, payload == null ? "" : payload);
                scheduleFlushLocked(RATE_LIMIT_MS - (now - last));
                return true;
            }
            lastSentMs.remove(topic);
            putBounded(lastSentMs, topic, now);
            pendingPayload.remove(topic);
            return false;
        }
    }

    void clear() {
        synchronized (lock) {
            pendingPayload.clear();
            if (pendingFlush != null) {
                mainHandler.removeCallbacks(pendingFlush);
                pendingFlush = null;
            }
        }
    }

    private void scheduleFlushLocked(long delayMs) {
        if (pendingFlush != null) return;
        pendingFlush = this::flush;
        mainHandler.postDelayed(pendingFlush, Math.max(50L, delayMs));
    }

    private void flush() {
        Map<String, String> ready = new LinkedHashMap<>();
        long nextDelay = 0L;
        long now = System.currentTimeMillis();
        synchronized (lock) {
            pendingFlush = null;
            Iterator<Map.Entry<String, String>> it = pendingPayload.entrySet().iterator();
            while (it.hasNext()) {
                Map.Entry<String, String> entry = it.next();
                String topic = entry.getKey();
                Long last = lastSentMs.get(topic);
                if (last == null || (now - last) >= RATE_LIMIT_MS) {
                    ready.put(topic, entry.getValue());
                    lastSentMs.remove(topic);
                    putBounded(lastSentMs, topic, now);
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
        for (Map.Entry<String, String> entry : ready.entrySet()) {
            String payload = entry.getValue().isEmpty() ? null : entry.getValue();
            sink.send(entry.getKey(), payload);
        }
    }

    private static <V> void putBounded(LinkedHashMap<String, V> map, String key, V value) {
        if (map.size() >= MAX_TRACKED_TOPICS && !map.containsKey(key)) {
            Iterator<String> it = map.keySet().iterator();
            if (it.hasNext()) {
                it.next();
                it.remove();
            }
        }
        map.put(key, value);
    }
}
