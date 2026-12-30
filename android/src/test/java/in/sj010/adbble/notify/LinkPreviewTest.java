package in.sj010.adbble.notify;

public final class LinkPreviewTest {
    public static void main(String[] args) {
        testOpenGraphBeatsTitle();
        testTwitterAndTitleFallbacks();
        testBodyMetaIgnored();
        testPublicAndPrivateHosts();
        System.out.println("ALL LinkPreviewTest assertions passed");
    }

    private static void testOpenGraphBeatsTitle() {
        String html = "<html><head>"
                + "<meta property=\"og:title\" content=\"Hello &amp; Welcome\">"
                + "<meta property=\"og:description\" content=\"A  page&#39;s blurb\">"
                + "<meta name=\"og:site_name\" content=\"Example\">"
                + "<meta property=\"og:image\" content=\"/img/banner.jpg\">"
                + "<title>Ignored</title>"
                + "</head><body></body></html>";
        LinkPreviewHtmlParser.Head head = LinkPreview.parseHead(html, "https://example.com/post");
        assertEq("Hello & Welcome", head.title, "og title");
        assertEq("A page's blurb", head.description, "og description");
        assertEq("Example", head.siteName, "site name");
        assertEq("https://example.com/img/banner.jpg", head.imageUrl, "relative image");
    }

    private static void testTwitterAndTitleFallbacks() {
        String twitter = "<head><meta name=\"twitter:title\" content=\"Tweet\">"
                + "<meta name=\"description\" content=\"Fallback blurb\">"
                + "<meta name=\"twitter:image\" content=\"//cdn.example.com/a.png\">"
                + "</head>";
        LinkPreviewHtmlParser.Head head = LinkPreview.parseHead(twitter, "https://news.example.com/x");
        assertEq("Tweet", head.title, "twitter title");
        assertEq("Fallback blurb", head.description, "meta description");
        assertEq("https://cdn.example.com/a.png", head.imageUrl, "protocol-relative image");

        String titled = "<head><title>Hello\nWorld</title></head>";
        assertEq("Hello World", LinkPreview.parseHead(titled, "https://example.com/").title, "title tag");
        assertEq(null, LinkPreviewFetcher.resolveUrl("data:image/png;base64,aaaa", "https://example.com/"), "data uri");
    }

    private static void testBodyMetaIgnored() {
        String html = "<head><title>Head</title></head><body>"
                + "<meta property=\"og:title\" content=\"Body\"></body>";
        assertEq("Head", LinkPreview.parseHead(html, "https://example.com/").title, "ignore body meta");
    }

    private static void testPublicAndPrivateHosts() {
        assertTrue(LinkPreviewUrlPolicy.isFetchablePublicUrl("https://example.com/a"), "public https");
        assertTrue(LinkPreviewUrlPolicy.isFetchablePublicUrl("https://fdroid.org/page"), "fdroid hostname");
        assertTrue(!LinkPreviewUrlPolicy.isFetchablePublicUrl("http://192.168.1.20/admin"), "rfc1918");
        assertTrue(!LinkPreviewUrlPolicy.isFetchablePublicUrl("http://10.0.0.1/"), "ten net");
        assertTrue(!LinkPreviewUrlPolicy.isFetchablePublicUrl("http://127.0.0.1/"), "loopback");
        assertTrue(!LinkPreviewUrlPolicy.isFetchablePublicUrl("http://localhost/x"), "localhost");
        assertTrue(!LinkPreviewUrlPolicy.isFetchablePublicUrl("https://printer.local/"), "local tld");
        assertTrue(!LinkPreviewUrlPolicy.isFetchablePublicUrl("https://169.254.1.1/"), "link local");
        assertTrue(!LinkPreviewUrlPolicy.isFetchablePublicUrl("https://[fe80::1]/"), "ipv6 link local");
        assertTrue(!LinkPreviewUrlPolicy.isFetchablePublicUrl("file:///tmp/x"), "file scheme");
    }

    private static void assertEq(Object expected, Object actual, String message) {
        if (expected == null ? actual != null : !expected.equals(actual)) {
            throw new AssertionError(message + " expected [" + expected + "] got [" + actual + "]");
        }
    }

    private static void assertTrue(boolean value, String message) {
        if (!value) throw new AssertionError(message);
    }
}
