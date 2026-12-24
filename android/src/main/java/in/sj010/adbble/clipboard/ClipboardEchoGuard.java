package in.sj010.adbble.clipboard;

/**
 * Echo-loop guard shared by every clipboard tier.
 *
 * A clip the Mac wrote to the phone is remembered until replaced or cleared so
 * neither the Shizuku monitor nor a post-sleep pull bounces it back to the Mac.
 * One text slot plus one image-hash slot, both overwritten: nothing is queued,
 * nothing accumulates while the link is down.
 */
public final class ClipboardEchoGuard {
    private static final ClipboardEchoGuard INSTANCE = new ClipboardEchoGuard();

    public static ClipboardEchoGuard get() {
        return INSTANCE;
    }

    private final Object lock = new Object();
    private String text;
    private String sha256;

    private ClipboardEchoGuard() {
    }

    /** Records a text clip written by the Mac. */
    public void markText(String value) {
        synchronized (lock) {
            text = value != null ? value.trim() : null;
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
        }
    }

    /**
     * True when this text matches the last Mac push. Does not expire across
     * Mac sleep/wake; cleared automatically when a different clip is read.
     */
    public boolean consumeTextEcho(String value) {
        synchronized (lock) {
            if (text == null || value == null) return false;
            if (!text.equals(value.trim())) {
                text = null;
                return false;
            }
            return true;
        }
    }

    /**
     * True when this hash matches the last Mac image push. Does not expire
     * across Mac sleep/wake; cleared when a different image is read.
     */
    public boolean consumeShaEcho(String value) {
        synchronized (lock) {
            if (sha256 == null || value == null) return false;
            if (!sha256.equalsIgnoreCase(value)) {
                sha256 = null;
                return false;
            }
            return true;
        }
    }

    /** Read-only variant used where the slot must stay armed for the next reader. */
    public boolean isRecentSha(String value) {
        synchronized (lock) {
            return sha256 != null && value != null && sha256.equalsIgnoreCase(value);
        }
    }
}
