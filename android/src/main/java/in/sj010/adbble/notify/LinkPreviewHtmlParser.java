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
abstract class LinkPreviewHtmlParser {
    public String title;
    public String description;
    public String siteName;
    /** Raw image bytes, or null. The caller downscales for the notification. */
    public byte[] image;
    static final int MAX_REDIRECTS = 5;
    static final int MAX_HTML_BYTES = 256 * 1024;
    static final int MAX_IMAGE_BYTES = 5 * 1024 * 1024;
    static final int TIMEOUT_MS = 6000;
    static final String CRAWLER_UA =
            "facebookexternalhit/1.1 (+http://www.facebook.com/externalhit_uatext.php)";
    static final String BROWSER_UA =
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15";
    static final Pattern META = Pattern.compile(
            "<meta\\b([^>]*)>", Pattern.CASE_INSENSITIVE);
    static final Pattern TITLE = Pattern.compile(
            "<title\\b[^>]*>(.*?)</title>", Pattern.CASE_INSENSITIVE | Pattern.DOTALL);
    static final Pattern ATTR = Pattern.compile(
            "([a-zA-Z_:][-a-zA-Z0-9_:.]*)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s\"'=<>`]+))");
    static final Pattern NUMERIC_ENTITY = Pattern.compile("&#(x[0-9a-fA-F]+|[0-9]+);");
    static boolean notBlank(String value) {
        return value != null && !value.trim().isEmpty();
    }
    public boolean useful() {
        return notBlank(title) || notBlank(description) || (image != null && image.length > 0);
    }
    static boolean headClosed(ByteArrayOutputStream buf) {
        byte[] data = buf.toByteArray();
        int start = Math.max(0, data.length - 1024);
        String tail = new String(data, start, data.length - start, StandardCharsets.ISO_8859_1);
        return tail.toLowerCase(Locale.US).contains("</head>");
    }
    /** HTML may stop at {@code </head>} or the byte cap. Images must fit whole. */
    static byte[] readCapped(InputStream in, int maxBytes, boolean htmlHead) throws java.io.IOException {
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
    static final class Body {
        final String finalUrl;
        final String contentType;
        final byte[] bytes;

        Body(String finalUrl, String contentType, byte[] bytes) {
            this.finalUrl = finalUrl;
            this.contentType = contentType;
            this.bytes = bytes;
        }
    }
    static String charsetName(String contentType) {
        if (contentType == null) return null;
        Matcher matcher = Pattern.compile("charset\\s*=\\s*\"?([^\\s;\"]+)", Pattern.CASE_INSENSITIVE)
                .matcher(contentType);
        if (!matcher.find()) return null;
        String name = matcher.group(1).trim();
        return name.isEmpty() ? null : name;
    }
    static String decodeHtml(byte[] data, String contentType) {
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
    static final class Page {
        final String html;
        final String finalUrl;

        Page(String html, String finalUrl) {
            this.html = html;
            this.finalUrl = finalUrl;
        }
    }
    static String decodeEntities(String text) {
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
    static String cleanText(String raw) {
        if (raw == null) return null;
        String collapsed = decodeEntities(raw).replaceAll("\\s+", " ").trim();
        return collapsed.isEmpty() ? null : collapsed;
    }
    static void putFirst(Map<String, String> meta, String key, String content) {
        if (!notBlank(key)) return;
        String lowered = key.toLowerCase(Locale.US);
        if (!meta.containsKey(lowered)) meta.put(lowered, content);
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
}
