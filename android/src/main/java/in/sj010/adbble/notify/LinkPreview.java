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
public final class LinkPreview {
    public final String title;
    public final String description;
    public final String siteName;
    /** Raw image bytes, or null. The caller downscales for the notification. */
    public final byte[] image;

    private static final int MAX_REDIRECTS = 5;
    private static final int MAX_HTML_BYTES = 256 * 1024;
    private static final int MAX_IMAGE_BYTES = 5 * 1024 * 1024;
    private static final int TIMEOUT_MS = 6000;
    private static final String CRAWLER_UA =
            "facebookexternalhit/1.1 (+http://www.facebook.com/externalhit_uatext.php)";
    private static final String BROWSER_UA =
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15";

    private static final Pattern META = Pattern.compile(
            "<meta\\b([^>]*)>", Pattern.CASE_INSENSITIVE);
    private static final Pattern TITLE = Pattern.compile(
            "<title\\b[^>]*>(.*?)</title>", Pattern.CASE_INSENSITIVE | Pattern.DOTALL);
    private static final Pattern ATTR = Pattern.compile(
            "([a-zA-Z_:][-a-zA-Z0-9_:.]*)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s\"'=<>`]+))");
    private static final Pattern NUMERIC_ENTITY = Pattern.compile("&#(x[0-9a-fA-F]+|[0-9]+);");

    private LinkPreview(String title, String description, String siteName, byte[] image) {
        this.title = title;
        this.description = description;
        this.siteName = siteName;
        this.image = image;
    }

    public boolean useful() {
        return notBlank(title) || notBlank(description) || (image != null && image.length > 0);
    }

    /**
     * Fetches one public http(s) page. Null on timeout, private host, non-HTML,
     * or a page with no title, description, or image.
     */
    public static LinkPreview fetch(String url) {
        if (!isFetchablePublicUrl(url)) return null;
        Head chosen = null;
        for (String ua : new String[] {CRAWLER_UA, BROWSER_UA}) {
            Page page = fetchHtml(url, ua);
            if (page == null) continue;
            Head parsed = parseHead(page.html, page.finalUrl);
            if (notBlank(parsed.title) || notBlank(parsed.imageUrl)) {
                chosen = parsed;
                break;
            }
            if (chosen == null && notBlank(parsed.description)) {
                chosen = parsed;
            }
        }
        if (chosen == null) return null;

        byte[] image = null;
        if (notBlank(chosen.imageUrl) && isFetchablePublicUrl(chosen.imageUrl)) {
            image = downloadImage(chosen.imageUrl);
        }
        LinkPreview preview = new LinkPreview(chosen.title, chosen.description, chosen.siteName, image);
        return preview.useful() ? preview : null;
    }

    /**
     * Blocks loopback, link-local, {@code .local}, and RFC1918 / ULA hosts.
     * Host-string check only, same as the Mac preview fetch.
     */
    static boolean isFetchablePublicUrl(String raw) {
        if (raw == null || raw.isEmpty()) return false;
        URL url;
        try {
            url = new URL(raw.trim());
        } catch (MalformedURLException e) {
            return false;
        }
        String scheme = url.getProtocol();
        if (scheme == null) return false;
        scheme = scheme.toLowerCase(Locale.US);
        if (!"http".equals(scheme) && !"https".equals(scheme)) return false;
        String host = url.getHost();
        if (host == null || host.isEmpty()) return false;
        host = host.toLowerCase(Locale.US);
        if (host.startsWith("[") && host.endsWith("]") && host.length() > 2) {
            host = host.substring(1, host.length() - 1);
        }
        if ("localhost".equals(host) || host.endsWith(".local") || host.endsWith(".localhost")
                || "0.0.0.0".equals(host)) {
            return false;
        }
        if ("::1".equals(host) || host.startsWith("fe80:")
                || (host.indexOf(':') >= 0 && (host.startsWith("fc") || host.startsWith("fd")))) {
            return false;
        }
        String[] parts = host.split("\\.", -1);
        if (parts.length == 4) {
            int[] octets = new int[4];
            boolean ipv4 = true;
            for (int i = 0; i < 4; i++) {
                try {
                    octets[i] = Integer.parseInt(parts[i]);
                } catch (NumberFormatException e) {
                    ipv4 = false;
                    break;
                }
                if (octets[i] < 0 || octets[i] > 255) {
                    ipv4 = false;
                    break;
                }
            }
            if (ipv4) {
                int a = octets[0];
                int b = octets[1];
                if (a == 127 || a == 10 || a == 0) return false;
                if (a == 169 && b == 254) return false;
                if (a == 172 && b >= 16 && b <= 31) return false;
                if (a == 192 && b == 168) return false;
                if (a == 100 && b >= 64 && b <= 127) return false;
            }
        }
        return true;
    }

    static Head parseHead(String html, String baseUrl) {
        String head = html;
        if (html != null) {
            Matcher end = Pattern.compile("</head>", Pattern.CASE_INSENSITIVE).matcher(html);
            if (end.find()) head = html.substring(0, end.end());
        } else {
            head = "";
        }

        Map<String, String> meta = new HashMap<>();
        Matcher metas = META.matcher(head);
        while (metas.find()) {
            Map<String, String> attrs = parseAttributes(metas.group(1));
            String content = cleanText(attrs.get("content"));
            if (!notBlank(content)) continue;
            putFirst(meta, attrs.get("property"), content);
            putFirst(meta, attrs.get("name"), content);
            String itemprop = attrs.get("itemprop");
            if (notBlank(itemprop)) putFirst(meta, "itemprop:" + itemprop.toLowerCase(Locale.US), content);
        }

        String titleTag = null;
        Matcher titles = TITLE.matcher(head);
        if (titles.find()) {
            String candidate = cleanText(titles.group(1));
            if (notBlank(candidate)) titleTag = candidate;
        }

        String title = first(meta, "og:title", "twitter:title", "itemprop:name");
        if (title == null) title = titleTag;
        String description = first(meta, "og:description", "twitter:description", "description", "itemprop:description");
        String siteName = first(meta, "og:site_name", "application-name");
        String rawImage = first(meta,
                "og:image:secure_url", "og:image", "og:image:url",
                "twitter:image", "twitter:image:src", "itemprop:image");
        return new Head(title, description, siteName, resolveUrl(rawImage, baseUrl));
    }

    private static Page fetchHtml(String url, String userAgent) {
        Body body = get(url, userAgent, "text/html,application/xhtml+xml;q=0.9,*/*;q=0.1",
                MAX_HTML_BYTES, true);
        if (body == null) return null;
        String type = body.contentType == null ? "" : body.contentType.toLowerCase(Locale.US);
        if (!type.isEmpty() && !type.contains("html") && !type.contains("xhtml")) return null;
        String html = decodeHtml(body.bytes, body.contentType);
        if (html == null || html.isEmpty()) return null;
        return new Page(html, body.finalUrl);
    }

    private static byte[] downloadImage(String url) {
        Body body = get(url, BROWSER_UA, "image/*,*/*;q=0.8", MAX_IMAGE_BYTES, false);
        if (body == null || body.bytes.length == 0) return null;
        String type = body.contentType == null ? "" : body.contentType.toLowerCase(Locale.US);
        if (!type.isEmpty() && !type.startsWith("image/") && !type.contains("octet-stream")) return null;
        return body.bytes;
    }

    private static Body get(String start, String userAgent, String accept, int maxBytes, boolean htmlHead) {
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

    /** HTML may stop at {@code </head>} or the byte cap. Images must fit whole. */
    private static byte[] readCapped(InputStream in, int maxBytes, boolean htmlHead) throws java.io.IOException {
        ByteArrayOutputStream buf = new ByteArrayOutputStream();
        byte[] chunk = new byte[8192];
        int n;
        while ((n = in.read(chunk)) >= 0) {
            int room = maxBytes - buf.size();
            if (room <= 0) return htmlHead ? buf.toByteArray() : null;
            int take = Math.min(n, room);
            buf.write(chunk, 0, take);
            if (take < n) return htmlHead ? buf.toByteArray() : null;
            if (htmlHead && headClosed(buf)) return buf.toByteArray();
        }
        return buf.toByteArray();
    }

    private static boolean headClosed(ByteArrayOutputStream buf) {
        byte[] data = buf.toByteArray();
        int start = Math.max(0, data.length - 1024);
        String tail = new String(data, start, data.length - start, StandardCharsets.ISO_8859_1);
        return tail.toLowerCase(Locale.US).contains("</head>");
    }

    private static String decodeHtml(byte[] data, String contentType) {
        String named = charsetName(contentType);
        if (named != null) {
            try {
                return new String(data, named);
            } catch (Exception ignored) {
                // Fall through to UTF-8, then Latin-1.
            }
        }
        try {
            CharsetDecoder decoder = StandardCharsets.UTF_8.newDecoder()
                    .onMalformedInput(CodingErrorAction.REPORT)
                    .onUnmappableCharacter(CodingErrorAction.REPORT);
            return decoder.decode(ByteBuffer.wrap(data)).toString();
        } catch (CharacterCodingException e) {
            return new String(data, StandardCharsets.ISO_8859_1);
        }
    }

    private static String charsetName(String contentType) {
        if (contentType == null) return null;
        Matcher matcher = Pattern.compile("charset\\s*=\\s*\"?([^\\s;\"]+)", Pattern.CASE_INSENSITIVE)
                .matcher(contentType);
        if (!matcher.find()) return null;
        String name = matcher.group(1).trim();
        return name.isEmpty() ? null : name;
    }

    private static Map<String, String> parseAttributes(String raw) {
        Map<String, String> out = new HashMap<>();
        if (raw == null) return out;
        Matcher matcher = ATTR.matcher(raw);
        while (matcher.find()) {
            String value = matcher.group(2);
            if (value == null) value = matcher.group(3);
            if (value == null) value = matcher.group(4);
            if (value != null) out.put(matcher.group(1).toLowerCase(Locale.US), value);
        }
        return out;
    }

    private static void putFirst(Map<String, String> meta, String key, String content) {
        if (!notBlank(key)) return;
        String lowered = key.toLowerCase(Locale.US);
        if (!meta.containsKey(lowered)) meta.put(lowered, content);
    }

    private static String first(Map<String, String> meta, String... keys) {
        for (String key : keys) {
            String value = meta.get(key);
            if (notBlank(value)) return value;
        }
        return null;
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

    static String cleanText(String raw) {
        if (raw == null) return null;
        String collapsed = decodeEntities(raw).replaceAll("\\s+", " ").trim();
        return collapsed.isEmpty() ? null : collapsed;
    }

    private static String decodeEntities(String text) {
        if (text.indexOf('&') < 0) return text;
        String named = text
                .replace("&amp;", "&")
                .replace("&lt;", "<")
                .replace("&gt;", ">")
                .replace("&quot;", "\"")
                .replace("&#39;", "'")
                .replace("&apos;", "'")
                .replace("&nbsp;", " ");
        Matcher matcher = NUMERIC_ENTITY.matcher(named);
        StringBuffer out = new StringBuffer();
        while (matcher.find()) {
            String code = matcher.group(1);
            int cp;
            try {
                cp = (code.charAt(0) == 'x' || code.charAt(0) == 'X')
                        ? Integer.parseInt(code.substring(1), 16)
                        : Integer.parseInt(code, 10);
            } catch (NumberFormatException e) {
                matcher.appendReplacement(out, Matcher.quoteReplacement(matcher.group()));
                continue;
            }
            if (cp < 0 || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) {
                matcher.appendReplacement(out, Matcher.quoteReplacement(matcher.group()));
                continue;
            }
            matcher.appendReplacement(out, Matcher.quoteReplacement(new String(Character.toChars(cp))));
        }
        matcher.appendTail(out);
        return out.toString();
    }

    private static boolean notBlank(String value) {
        return value != null && !value.trim().isEmpty();
    }

    static final class Head {
        final String title;
        final String description;
        final String siteName;
        final String imageUrl;

        Head(String title, String description, String siteName, String imageUrl) {
            this.title = title;
            this.description = description;
            this.siteName = siteName;
            this.imageUrl = imageUrl;
        }
    }

    private static final class Page {
        final String html;
        final String finalUrl;

        Page(String html, String finalUrl) {
            this.html = html;
            this.finalUrl = finalUrl;
        }
    }

    private static final class Body {
        final String finalUrl;
        final String contentType;
        final byte[] bytes;

        Body(String finalUrl, String contentType, byte[] bytes) {
            this.finalUrl = finalUrl;
            this.contentType = contentType;
            this.bytes = bytes;
        }
    }
}
