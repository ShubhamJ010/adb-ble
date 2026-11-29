package in.sj010.adbble.clipboard;

import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.LinkedList;
import java.util.List;

/**
 * Thread-safe, bounded in-memory clipboard history.
 * KISS: Fixed capacity ring buffer, no disk writes, deduplicated.
 */
public class ClipboardHistory {
    public static final int DEFAULT_MAX_ITEMS = 10;
    public static final int MIN_ITEMS = 5;
    public static final int MAX_ITEMS_CAP = 50;
    public static final int MAX_ITEM_BYTES = 16384;
    public static final int MAX_ITEM_LENGTH = MAX_ITEM_BYTES;
    /** ASCII Record Separator — unambiguous delimiter that never appears in clipboard text. */
    public static final String ENTRY_DELIMITER = "\u001E";

    private final LinkedList<String> items = new LinkedList<>();
    private int maxItems = DEFAULT_MAX_ITEMS;

    /** The Mac sets this from Settings → Clipboard Sync → History Size. */
    public synchronized void setMaxItems(int value) {
        maxItems = Math.max(MIN_ITEMS, Math.min(MAX_ITEMS_CAP, value));
        while (items.size() > maxItems) {
            items.removeLast();
        }
    }

    public synchronized int getMaxItems() {
        return maxItems;
    }

    public synchronized boolean push(String text) {
        if (text == null) return false;
        String clean = text.trim();
        if (clean.isEmpty()) return false;

        // Hard clamp text UTF-8 byte length to protect BLE packet queues & single ATT MTU
        clean = clampUtf8(clean, MAX_ITEM_BYTES);

        // Deduplicate against the most recent item
        if (!items.isEmpty() && items.getFirst().equals(clean)) {
            return false;
        }

        items.addFirst(clean);
        while (items.size() > maxItems) {
            items.removeLast();
        }
        return true;
    }

    /**
     * Clamps a String to at most maxBytes in UTF-8 representation without
     * breaking surrogate pairs or multi-byte code points. Appends an ellipsis if truncated.
     */
    public static String clampUtf8(String text, int maxBytes) {
        if (text == null) return "";
        byte[] bytes = text.getBytes(StandardCharsets.UTF_8);
        if (bytes.length <= maxBytes) {
            return text;
        }

        // Ellipsis "…" is 3 bytes in UTF-8 (\u2026)
        int targetBytes = maxBytes - 3;
        if (targetBytes <= 0) {
            return "…";
        }

        StringBuilder sb = new StringBuilder();
        int currentBytes = 0;
        int i = 0;
        int len = text.length();
        while (i < len) {
            int cp = text.codePointAt(i);
            int charCount = Character.charCount(cp);

            int cpBytes;
            if (cp <= 0x7F) {
                cpBytes = 1;
            } else if (cp <= 0x7FF) {
                cpBytes = 2;
            } else if (cp <= 0xFFFF) {
                cpBytes = 3;
            } else {
                cpBytes = 4;
            }

            if (currentBytes + cpBytes > targetBytes) {
                break;
            }
            sb.appendCodePoint(cp);
            currentBytes += cpBytes;
            i += charCount;
        }
        sb.append("…");
        return sb.toString();
    }

    public synchronized String getTop() {
        return items.isEmpty() ? "" : items.getFirst();
    }

    public synchronized List<String> getAll() {
        return new ArrayList<>(items);
    }

    public synchronized String getFormattedHistory() {
        if (items.isEmpty()) {
            return "[Empty]";
        }
        StringBuilder sb = new StringBuilder();
        boolean first = true;
        for (String item : items) {
            if (!first) sb.append(ENTRY_DELIMITER);
            first = false;
            sb.append(item);
        }
        return sb.toString();
    }
}
