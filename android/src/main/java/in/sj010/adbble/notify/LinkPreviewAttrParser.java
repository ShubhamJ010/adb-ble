package in.sj010.adbble.notify;

import java.util.HashMap;
import java.util.Locale;
import java.util.Map;

/** Linear, backtracking-free HTML head attribute and title helpers. */
final class LinkPreviewAttrParser {
    private LinkPreviewAttrParser() {}

    static String extractTitleTag(String head, String lowerHead) {
        int start = 0;
        while ((start = lowerHead.indexOf("<title", start)) >= 0) {
            int after = start + 6;
            if (after < lowerHead.length() && Character.isLetterOrDigit(lowerHead.charAt(after))) {
                start = after;
                continue;
            }
            int openEnd = head.indexOf('>', after);
            if (openEnd < 0) return null;
            int close = lowerHead.indexOf("</title>", openEnd + 1);
            if (close < 0) return null;
            String candidate = LinkPreviewHtmlParser.cleanText(head.substring(openEnd + 1, close));
            return LinkPreviewHtmlParser.notBlank(candidate) ? candidate : null;
        }
        return null;
    }

    static Map<String, String> parseAttributes(String raw) {
        Map<String, String> out = new HashMap<>();
        if (raw == null) return out;
        int len = raw.length();
        int i = 0;
        while (i < len) {
            i = skipWhitespace(raw, i);
            int nameEnd = readAttrNameEnd(raw, i);
            if (nameEnd == i) {
                i++;
                continue;
            }
            String name = raw.substring(i, nameEnd).toLowerCase(Locale.US);
            i = skipWhitespace(raw, nameEnd);
            if (i >= len || raw.charAt(i) != '=') continue;
            i = skipWhitespace(raw, i + 1);
            if (i >= len) break;
            int[] next = new int[1];
            String value = readAttrValue(raw, i, next);
            if (value == null) break;
            out.put(name, value);
            i = next[0];
        }
        return out;
    }

    private static int skipWhitespace(String raw, int pos) {
        int len = raw.length();
        int i = pos;
        while (i < len && Character.isWhitespace(raw.charAt(i))) i++;
        return i;
    }

    private static int readAttrNameEnd(String raw, int start) {
        int len = raw.length();
        int i = start;
        while (i < len && isAttrNameChar(raw.charAt(i), i == start)) i++;
        return i;
    }

    private static String readAttrValue(String raw, int start, int[] nextPos) {
        int len = raw.length();
        char first = raw.charAt(start);
        if (first == '"' || first == '\'') {
            int end = raw.indexOf(first, start + 1);
            if (end < 0) return null;
            nextPos[0] = end + 1;
            return raw.substring(start + 1, end);
        }
        int end = start;
        while (end < len && !isAttrValueStop(raw.charAt(end))) end++;
        nextPos[0] = end;
        return raw.substring(start, end);
    }

    private static boolean isAttrNameChar(char c, boolean first) {
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' || c == ':') return true;
        return !first && ((c >= '0' && c <= '9') || c == '-' || c == '.');
    }

    private static boolean isAttrValueStop(char c) {
        return Character.isWhitespace(c) || c == '"' || c == '\''
                || c == '=' || c == '<' || c == '>' || c == '`';
    }
}
