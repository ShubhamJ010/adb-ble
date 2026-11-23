package in.sj010.adbble;

import java.util.ArrayList;
import java.util.LinkedList;
import java.util.List;

/**
 * Thread-safe, bounded in-memory clipboard history.
 * KISS: Fixed capacity ring buffer, no disk writes, deduplicated.
 */
public class ClipboardHistory {
    public static final int MAX_ITEMS = 10;
    public static final int MAX_ITEM_LENGTH = 500;

    private final LinkedList<String> items = new LinkedList<>();

    public synchronized boolean push(String text) {
        if (text == null) return false;
        String clean = text.trim();
        if (clean.isEmpty()) return false;

        // Hard clamp text length to protect BLE packet queues & memory
        if (clean.length() > MAX_ITEM_LENGTH) {
            clean = clean.substring(0, MAX_ITEM_LENGTH) + "…";
        }

        // Deduplicate against the most recent item
        if (!items.isEmpty() && items.getFirst().equals(clean)) {
            return false;
        }

        items.addFirst(clean);
        while (items.size() > MAX_ITEMS) {
            items.removeLast();
        }
        return true;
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
        int idx = 1;
        for (String item : items) {
            sb.append(idx++).append(". ").append(item).append("\n");
        }
        return sb.toString().trim();
    }
}
