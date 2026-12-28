package in.sj010.adbble.adb;

import java.util.LinkedHashSet;
import java.util.Set;

/**
 * Pure parser for the shell snapshot used by {@link AdbWifi#queryAdbPortViaShizuku()}.
 *
 * <p>Resolves the listening wireless-ADB port while rejecting unrelated shell-UID daemons
 * (e.g. file-manager helpers listening on loopback or named wildcard sockets) and other
 * unnamed wildcard listeners running under non-ADB UIDs.
 */
abstract class AdbPortResolverSupport {
    static final int UID_ROOT = 0;
    static final int UID_SHELL = 2000;
    static final int MIN_EPHEMERAL_PORT = 1025;
    static final int MAX_TCP_PORT = 65535;
    static final int EXCLUDED_PORT = 51114;
    static final String MARKER_PROP = "===PROP===";
    static final String MARKER_NETSTAT = "===NETSTAT===";
    static final String MARKER_PROC = "===PROC===";
    /**
     * Single-pass shell command emitting {@code service.adb.tls.port}, listening {@code netstat}
     * sockets with PID/program metadata, and {@code TCP_LISTEN} ({@code 0A}) rows from
     * {@code /proc/net/tcp*}.
     *
     * <p>Fast path: when the {@code service.adb.tls.port} property already holds a usable port
     * (the common case while wireless ADB is on), skip the expensive {@code netstat} process
     * and only emit the property plus the {@code /proc} rows used to validate it. The parser
     * still rejects a stale property that no longer appears in {@code /proc}.
     */
    static final String PORT_QUERY_CMD =
            "P=$(getprop service.adb.tls.port); "
            + "if [ -n \"$P\" ] && [ \"$P\" -gt 1024 ] 2>/dev/null; then "
            + "echo '" + MARKER_PROP + "'; echo \"$P\"; "
            + "echo '" + MARKER_PROC + "'; cat /proc/net/tcp /proc/net/tcp6 2>/dev/null | grep ' 0A '; "
            + "else "
            + "echo '" + MARKER_PROP + "'; getprop service.adb.tls.port 2>/dev/null; "
            + "echo '" + MARKER_NETSTAT + "'; netstat -tlnp 2>/dev/null | grep -E 'LISTEN|PID/Program'; "
            + "echo '" + MARKER_PROC + "'; cat /proc/net/tcp /proc/net/tcp6 2>/dev/null | grep ' 0A '; "
            + "fi";
    static boolean isWildcardHost(String host) {
        return "0.0.0.0".equals(host)
                || "[::]".equals(host)
                || "::".equals(host)
                || "*".equals(host);
    }
    static boolean isAdbdProcess(String proc) {
        if ("adbd".equals(proc)) {
            return true;
        }
        int slash = proc.indexOf('/');
        if (slash <= 0 || slash >= proc.length() - 1) {
            return false;
        }
        for (int i = 0; i < slash; i++) {
            char c = proc.charAt(i);
            if (c < '0' || c > '9') {
                return false;
            }
        }
        return "adbd".equals(proc.substring(slash + 1));
    }
    static int parseIntSafe(String s, int fallback) {
        try {
            return Integer.parseInt(s);
        } catch (NumberFormatException ignored) {
            return fallback;
        }
    }
    static int parseDecimalPort(String s) {
        int port = parseIntSafe(s, -1);
        return (port >= MIN_EPHEMERAL_PORT && port <= MAX_TCP_PORT) ? port : 0;
    }
    /** Returns true if the row carried a PID/Program column. */
    static boolean parseNetstatListenRow(
            String line,
            Set<Integer> adbdWildcard,
            Set<Integer> unnamedWildcard,
            Set<Integer> namedOther) {
        String[] parts = line.split("\\s+");
        if (parts.length < 6 || !parts[0].startsWith("tcp") || !"LISTEN".equals(parts[5])) {
            return false;
        }

        String localAddr = parts[3];
        int lastColon = localAddr.lastIndexOf(':');
        if (lastColon <= 0 || lastColon >= localAddr.length() - 1) {
            return parts.length >= 7;
        }

        int port = parseDecimalPort(localAddr.substring(lastColon + 1));
        if (port <= 0) {
            return parts.length >= 7;
        }

        if (parts.length < 7) {
            return false;
        }

        String host = localAddr.substring(0, lastColon);
        boolean isWildcard = isWildcardHost(host);
        String proc = parts[6];

        if ("-".equals(proc)) {
            if (isWildcard) {
                unnamedWildcard.add(port);
            }
        } else if (isAdbdProcess(proc)) {
            if (isWildcard) {
                adbdWildcard.add(port);
            }
        } else {
            namedOther.add(port);
        }
        return true;
    }
    static int parseHexPort(String hex) {
        try {
            int port = Integer.parseInt(hex, 16);
            return (port >= MIN_EPHEMERAL_PORT && port <= MAX_TCP_PORT) ? port : 0;
        } catch (NumberFormatException ignored) {
            return 0;
        }
    }
    static boolean isWildcardHexAddr(String hexAddr) {
        if (hexAddr.isEmpty()) {
            return false;
        }
        if ("0000000000000000FFFF000000000000".equalsIgnoreCase(hexAddr)) {
            return true;
        }
        for (int i = 0; i < hexAddr.length(); i++) {
            if (hexAddr.charAt(i) != '0') {
                return false;
            }
        }
        return true;
    }
    enum Section {
        NONE, PROP, NETSTAT, PROC
    }
}
