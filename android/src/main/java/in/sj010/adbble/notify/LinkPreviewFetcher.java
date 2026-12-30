package in.sj010.adbble.notify;

import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.MalformedURLException;
import java.net.URL;
import java.util.Locale;

final class LinkPreviewFetcher {
    private LinkPreviewFetcher() {}

    static LinkPreviewHtmlParser.Body get(String start, String userAgent, String accept, int maxBytes, boolean htmlHead) {
        String current = start;
        for (int hop = 0; hop <= LinkPreviewHtmlParser.MAX_REDIRECTS; hop++) {
            if (!LinkPreviewUrlPolicy.isFetchablePublicUrl(current)) return null;
            HttpURLConnection conn = null;
            try {
                URL url = new URL(current);
                conn = (HttpURLConnection) url.openConnection();
                conn.setInstanceFollowRedirects(false);
                conn.setConnectTimeout(LinkPreviewHtmlParser.TIMEOUT_MS);
                conn.setReadTimeout(LinkPreviewHtmlParser.TIMEOUT_MS);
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
                    bytes = LinkPreviewHtmlParser.readCapped(in, maxBytes, htmlHead);
                }
                if (bytes == null) return null;
                return new LinkPreviewHtmlParser.Body(current, contentType, bytes);
            } catch (Throwable ignored) {
                return null;
            } finally {
                if (conn != null) conn.disconnect();
            }
        }
        return null;
    }
    static byte[] downloadImage(String url) {
        LinkPreviewHtmlParser.Body body = get(url, LinkPreviewHtmlParser.BROWSER_UA,
                "image/*,*/*;q=0.8", LinkPreviewHtmlParser.MAX_IMAGE_BYTES, false);
        if (body == null || body.bytes.length == 0) return null;
        String type = body.contentType == null ? "" : body.contentType.toLowerCase(Locale.US);
        if (!type.isEmpty() && !type.startsWith("image/") && !type.contains("octet-stream")) return null;
        return body.bytes;
    }
    static LinkPreviewHtmlParser.Page fetchHtml(String url, String userAgent) {
        LinkPreviewHtmlParser.Body body = get(url, userAgent,
                "text/html,application/xhtml+xml;q=0.9,*/*;q=0.1",
                LinkPreviewHtmlParser.MAX_HTML_BYTES, true);
        if (body == null) return null;
        String type = body.contentType == null ? "" : body.contentType.toLowerCase(Locale.US);
        if (!type.isEmpty() && !type.contains("html") && !type.contains("xhtml")) return null;
        String html = LinkPreviewHtmlParser.decodeHtml(body.bytes, body.contentType);
        if (html == null || html.isEmpty()) return null;
        return new LinkPreviewHtmlParser.Page(html, body.finalUrl);
    }
    static String resolveUrl(String raw, String baseUrl) {
        if (!LinkPreviewHtmlParser.notBlank(raw) || !LinkPreviewHtmlParser.notBlank(baseUrl)) return null;
        String unescaped = LinkPreviewHtmlParser.decodeEntities(raw).trim();
        if (unescaped.isEmpty() || unescaped.regionMatches(true, 0, "data:", 0, 5)) return null;
        try {
            return new URL(new URL(baseUrl), unescaped).toString();
        } catch (MalformedURLException e) {
            return null;
        }
    }
}
