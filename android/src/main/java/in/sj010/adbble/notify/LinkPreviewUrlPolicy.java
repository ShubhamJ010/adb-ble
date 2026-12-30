package in.sj010.adbble.notify;

import java.net.MalformedURLException;
import java.net.URL;
import java.util.Locale;

final class LinkPreviewUrlPolicy {
    private LinkPreviewUrlPolicy() {}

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
        if (isBlockedHostName(host)) return false;
        int[] octets = parseIpv4(host);
        return octets == null || !isPrivateIpv4(octets);
    }
    private static boolean isBlockedHostName(String host) {
        if ("localhost".equals(host) || host.endsWith(".local") || host.endsWith(".localhost")
                || "0.0.0.0".equals(host)) {
            return true;
        }
        if ("::1".equals(host) || host.startsWith("fe80:")) return true;
        return host.indexOf(':') >= 0 && (host.startsWith("fc") || host.startsWith("fd"));
    }
    private static int[] parseIpv4(String host) {
        String[] parts = host.split("\\.", -1);
        if (parts.length != 4) return null;
        int[] octets = new int[4];
        for (int i = 0; i < 4; i++) {
            try {
                octets[i] = Integer.parseInt(parts[i]);
            } catch (NumberFormatException e) {
                return null;
            }
            if (octets[i] < 0 || octets[i] > 255) return null;
        }
        return octets;
    }
    private static boolean isPrivateIpv4(int[] octets) {
        int a = octets[0];
        int b = octets[1];
        if (a == 127 || a == 10 || a == 0) return true;
        if (a == 169 && b == 254) return true;
        if (a == 172 && b >= 16 && b <= 31) return true;
        if (a == 192 && b == 168) return true;
        return a == 100 && b >= 64 && b <= 127;
    }
}
