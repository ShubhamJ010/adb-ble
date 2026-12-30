package in.sj010.adbble.notify;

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

    public boolean useful() {
        return LinkPreviewHtmlParser.notBlank(title)
                || LinkPreviewHtmlParser.notBlank(description)
                || (image != null && image.length > 0);
    }

    static String first(Map<String, String> meta, String... keys) {
        for (String key : keys) {
            String value = meta.get(key);
            if (LinkPreviewHtmlParser.notBlank(value)) return value;
        }
        return null;
    }
    static LinkPreviewHtmlParser.Head parseHead(String html, String baseUrl) {
        String head = html;
        if (html != null) {
            Matcher end = Pattern.compile("</head>", Pattern.CASE_INSENSITIVE).matcher(html);
            if (end.find()) head = html.substring(0, end.end());
        } else {
            head = "";
        }

        Map<String, String> meta = new HashMap<>();
        String lowerHead = head.toLowerCase(Locale.US);
        int pos = 0;
        while ((pos = lowerHead.indexOf("<meta", pos)) >= 0) {
            int after = pos + 5;
            if (after < lowerHead.length() && Character.isLetterOrDigit(lowerHead.charAt(after))) {
                pos = after;
                continue;
            }
            int gt = head.indexOf('>', after);
            if (gt < 0) break;
            Map<String, String> attrs = LinkPreviewAttrParser.parseAttributes(head.substring(after, gt));
            String content = LinkPreviewHtmlParser.cleanText(attrs.get("content"));
            pos = gt + 1;
            if (!LinkPreviewHtmlParser.notBlank(content)) continue;
            LinkPreviewHtmlParser.putFirst(meta, attrs.get("property"), content);
            LinkPreviewHtmlParser.putFirst(meta, attrs.get("name"), content);
            String itemprop = attrs.get("itemprop");
            if (LinkPreviewHtmlParser.notBlank(itemprop)) {
                LinkPreviewHtmlParser.putFirst(meta, "itemprop:" + itemprop.toLowerCase(Locale.US), content);
            }
        }

        String titleTag = LinkPreviewAttrParser.extractTitleTag(head, lowerHead);

        String title = first(meta, "og:title", "twitter:title", "itemprop:name");
        if (title == null) title = titleTag;
        String description = first(meta, "og:description", "twitter:description", "description", "itemprop:description");
        String siteName = first(meta, "og:site_name", "application-name");
        String rawImage = first(meta,
                "og:image:secure_url", "og:image", "og:image:url",
                "twitter:image", "twitter:image:src", "itemprop:image");
        return new LinkPreviewHtmlParser.Head(title, description, siteName,
                LinkPreviewFetcher.resolveUrl(rawImage, baseUrl));
    }
    /**
     * Fetches one public http(s) page. Null on timeout, host, non-HTML,
     * or a page with no title, description, or image.
     */
    public static LinkPreview fetch(String url) {
        if (!LinkPreviewUrlPolicy.isFetchablePublicUrl(url)) return null;
        LinkPreviewHtmlParser.Head chosen = null;
        for (String ua : new String[] {LinkPreviewHtmlParser.CRAWLER_UA, LinkPreviewHtmlParser.BROWSER_UA}) {
            LinkPreviewHtmlParser.Page page = LinkPreviewFetcher.fetchHtml(url, ua);
            if (page == null) continue;
            LinkPreviewHtmlParser.Head parsed = parseHead(page.html, page.finalUrl);
            if (LinkPreviewHtmlParser.notBlank(parsed.title) || LinkPreviewHtmlParser.notBlank(parsed.imageUrl)) {
                chosen = parsed;
                break;
            }
            if (chosen == null && LinkPreviewHtmlParser.notBlank(parsed.description)) {
                chosen = parsed;
            }
        }
        if (chosen == null) return null;

        byte[] image = null;
        if (LinkPreviewHtmlParser.notBlank(chosen.imageUrl)
                && LinkPreviewUrlPolicy.isFetchablePublicUrl(chosen.imageUrl)) {
            image = LinkPreviewFetcher.downloadImage(chosen.imageUrl);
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
