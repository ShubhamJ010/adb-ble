package in.sj010.adbble.clipboard;

/**
 * Echo-loop guard shared by every clipboard tier.
 *
 * A clip the Mac wrote to the phone is remembered for a short window so neither
 * the Shizuku monitor nor the focus reader bounces it straight back. One text
 * slot plus one image-hash slot, both overwritten: nothing is queued, nothing
 * accumulates while the link is down.
 */
public final class ClipboardEchoGuard {
    private static final long TTL_MS = 3000L;
    private static final ClipboardEchoGuard INSTANCE = new ClipboardEchoGuard();

    public static ClipboardEchoGuard get() {
        return INSTANCE;
    }

    private final Object lock = new Object();
    private String text;
    private long textAt;
    private String sha256;
    private long shaAt;

    private ClipboardEchoGuard() {
    }

    /** Records a text clip written by the Mac. */
    public void markText(String value) {
        synchronized (lock) {
            text = value != null ? value.trim() : null;
            textAt = System.currentTimeMillis();
        }
    }

    /** Clears the text slot if a write attempt failed before reaching the clipboard. */
    public void clearTextIfMatches(String value) {
        synchronized (lock) {
            if (text != null && value != null && text.equals(value.trim())) {
                text = null;
            }
        }
    }

    /** Records the hash of an image written by the Mac. */
    public void markSha256(String value) {
        synchronized (lock) {
            sha256 = value;
            shaAt = System.currentTimeMillis();
        }
    }

    private static boolean isExpired(long timestamp) {
        return System.currentTimeMillis() - timestamp > TTL_MS;
    }

    /** True when this text is the echo of a recent Mac push. Consumes the slot. */
    public boolean consumeTextEcho(String value) {
        synchronized (lock) {
            if (text == null || value == null) return false;
            if (isExpired(textAt)) {
                text = null;
                return false;
            }
            if (!text.equals(value.trim())) return false;
            text = null;
            return true;
        }
    }

    /** True when this hash is the echo of a recent Mac image push. Consumes the slot. */
    public boolean consumeShaEcho(String value) {
        synchronized (lock) {
            if (sha256 == null || value == null) return false;
            if (isExpired(shaAt)) {
                sha256 = null;
                return false;
            }
            if (!sha256.equalsIgnoreCase(value)) return false;
            sha256 = null;
            return true;
        }
    }

    /** Read-only variant used where the slot must stay armed for the next reader. */
    public boolean isRecentSha(String value) {
        synchronized (lock) {
            if (sha256 == null || value == null) return false;
            if (isExpired(shaAt)) {
                sha256 = null;
                return false;
            }
            return sha256.equalsIgnoreCase(value);
        }
    }
}
