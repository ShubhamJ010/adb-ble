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
public final class LinkPreview extends LinkPreviewFetcher {
    static String first(Map<String, String> meta, String... keys) {
        for (String key : keys) {
            String value = meta.get(key);
            if (notBlank(value)) return value;
        }
        return null;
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
    /**
     * Fetches one public http(s) page. Null on timeout, host, non-HTML,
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
    LinkPreview(String title, String description, String siteName, byte[] image) {
        this.title = title;
        this.description = description;
        this.siteName = siteName;
        this.image = image;
    }
}
