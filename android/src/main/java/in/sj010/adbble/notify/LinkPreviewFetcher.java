package in.sj010.adbble.notify;

import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.MalformedURLException;
import java.net.URL;
import java.nio.ByteBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.CharsetDecoder;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;
import java.util.HashMap;
import java.util.Locale;
import java.util.Map;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * Open Graph preview for a link notification. Same fields and fetch limits as
 * the Mac {@code LinkPreviewCache}: title, description, site name, and image.
 * Returns null when the page cannot be fetched, so the caller keeps the plain
 * notification.
 */
abstract class LinkPreviewFetcher extends LinkPreviewUrlPolicy {
    static Body get(String start, String userAgent, String accept, int maxBytes, boolean htmlHead) {
        String current = start;
        for (int hop = 0; hop <= MAX_REDIRECTS; hop++) {
            if (!isFetchablePublicUrl(current)) return null;
            HttpURLConnection conn = null;
            try {
                URL url = new URL(current);
                conn = (HttpURLConnection) url.openConnection();
                conn.setInstanceFollowRedirects(false);
                conn.setConnectTimeout(TIMEOUT_MS);
                conn.setReadTimeout(TIMEOUT_MS);
                conn.setUseCaches(false);
                conn.setRequestProperty("User-Agent", userAgent);
                conn.setRequestProperty("Accept", accept);
                conn.setRequestProperty("Accept-Language", "en-US,en;q=0.9");
                int code = conn.getResponseCode();
                if (code >= 300 && code < 400) {
                    String location = conn.getHeaderField("Location");
                    if (location == null || location.trim().isEmpty()) return null;
                    current = new URL(url, location.trim()).toString();
                    continue;
                }
                if (code < 200 || code >= 300) return null;
                long advertised = conn.getContentLengthLong();
                if (advertised > maxBytes) return null;
                String contentType = conn.getContentType();
                byte[] bytes;
                try (InputStream in = conn.getInputStream()) {
                    bytes = readCapped(in, maxBytes, htmlHead);
                }
                if (bytes == null) return null;
                return new Body(current, contentType, bytes);
            } catch (Throwable ignored) {
                return null;
            } finally {
                if (conn != null) conn.disconnect();
            }
        }
        return null;
    }
    static byte[] downloadImage(String url) {
        Body body = get(url, BROWSER_UA, "image/*,*/*;q=0.8", MAX_IMAGE_BYTES, false);
        if (body == null || body.bytes.length == 0) return null;
        String type = body.contentType == null ? "" : body.contentType.toLowerCase(Locale.US);
        if (!type.isEmpty() && !type.startsWith("image/") && !type.contains("octet-stream")) return null;
        return body.bytes;
    }
    static Page fetchHtml(String url, String userAgent) {
        Body body = get(url, userAgent, "text/html,application/xhtml+xml;q=0.9,*/*;q=0.1",
                MAX_HTML_BYTES, true);
        if (body == null) return null;
        String type = body.contentType == null ? "" : body.contentType.toLowerCase(Locale.US);
        if (!type.isEmpty() && !type.contains("html") && !type.contains("xhtml")) return null;
        String html = decodeHtml(body.bytes, body.contentType);
        if (html == null || html.isEmpty()) return null;
        return new Page(html, body.finalUrl);
    }
    static String resolveUrl(String raw, String baseUrl) {
        if (!notBlank(raw) || !notBlank(baseUrl)) return null;
        String unescaped = decodeEntities(raw).trim();
        if (unescaped.isEmpty() || unescaped.regionMatches(true, 0, "data:", 0, 5)) return null;
        try {
            return new URL(new URL(baseUrl), unescaped).toString();
        } catch (MalformedURLException e) {
            return null;
        }
    }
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
            String candidate = cleanText(head.substring(openEnd + 1, close));
            return notBlank(candidate) ? candidate : null;
        }
        return null;
    }
    static Map<String, String> parseAttributes(String raw) {
        Map<String, String> out = new HashMap<>();
        if (raw == null) return out;
        int len = raw.length();
        int i = 0;
        while (i < len) {
            while (i < len && Character.isWhitespace(raw.charAt(i))) i++;
            int nameStart = i;
            while (i < len && isAttrNameChar(raw.charAt(i), i == nameStart)) i++;
            if (i == nameStart) { i++; continue; }
            String name = raw.substring(nameStart, i).toLowerCase(Locale.US);
            while (i < len && Character.isWhitespace(raw.charAt(i))) i++;
            if (i >= len || raw.charAt(i) != '=') continue;
            i++;
            while (i < len && Character.isWhitespace(raw.charAt(i))) i++;
            if (i >= len) break;
            char first = raw.charAt(i);
            String value;
            if (first == '"' || first == '\'') {
                int end = raw.indexOf(first, i + 1);
                if (end < 0) break;
                value = raw.substring(i + 1, end);
                i = end + 1;
            } else {
                int valStart = i;
                while (i < len && !isAttrValueStop(raw.charAt(i))) i++;
                value = raw.substring(valStart, i);
            }
            out.put(name, value);
        }
        return out;
    }
    private static boolean isAttrNameChar(char c, boolean first) {
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' || c == ':') return true;
        return !first && ((c >= '0' && c <= '9') || c == '-' || c == '.');
    }
    private static boolean isAttrValueStop(char c) {
        return Character.isWhitespace(c) || c == '"' || c == '\'' || c == '=' || c == '<' || c == '>' || c == '`';
    }
}
