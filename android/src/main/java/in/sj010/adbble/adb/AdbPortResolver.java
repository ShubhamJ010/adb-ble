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
final class AdbPortResolver {
    private static final int UID_ROOT = 0;
    private static final int UID_SHELL = 2000;
    private static final int MIN_EPHEMERAL_PORT = 1025;
    private static final int MAX_TCP_PORT = 65535;
    private static final int EXCLUDED_PORT = 51114;

    private static final String MARKER_PROP = "===PROP===";
    private static final String MARKER_NETSTAT = "===NETSTAT===";
    private static final String MARKER_PROC = "===PROC===";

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

    private enum Section {
        NONE, PROP, NETSTAT, PROC
    }

    private AdbPortResolver() {}

    static int resolve(String shellOutput) {
        if (shellOutput == null || shellOutput.isEmpty()) {
            return 0;
        }

        int propPort = 0;
        boolean hasNetstatPidCol = false;
        boolean procLinesSeen = false;

        Set<Integer> netstatAdbdWildcard = new LinkedHashSet<>();
        Set<Integer> netstatUnnamedWildcard = new LinkedHashSet<>();
        Set<Integer> netstatNamedOther = new LinkedHashSet<>();
        Set<Integer> procWildcardShell = new LinkedHashSet<>();

        Section section = Section.NONE;
        String[] lines = shellOutput.split("\\r?\\n");
        for (String rawLine : lines) {
            String line = rawLine.trim();
            if (line.isEmpty()) {
                continue;
            }
            if (MARKER_PROP.equals(line)) {
                section = Section.PROP;
                continue;
            }
            if (MARKER_NETSTAT.equals(line)) {
                section = Section.NETSTAT;
                continue;
            }
            if (MARKER_PROC.equals(line)) {
                section = Section.PROC;
                continue;
            }

            switch (section) {
                case PROP:
                    if (propPort == 0) {
                        int parsed = parseDecimalPort(line);
                        if (parsed > 0 && parsed != EXCLUDED_PORT) {
                            propPort = parsed;
                        }
                    }
                    break;

                case NETSTAT:
                    if (line.contains("PID/Program")) {
                        hasNetstatPidCol = true;
                        break;
                    }
                    if (parseNetstatListenRow(
                            line,
                            netstatAdbdWildcard,
                            netstatUnnamedWildcard,
                            netstatNamedOther)) {
                        hasNetstatPidCol = true;
                    }
                    break;

                case PROC:
                    procLinesSeen = true;
                    parseProcListenRow(line, procWildcardShell);
                    break;

                default:
                    break;
            }
        }

        // 1. Highest confidence: netstat directly attributed a wildcard LISTEN socket to adbd
        // (e.g. when Shizuku runs as root or SELinux permits reading adbd's /proc/<pid>/fd).
        if (!netstatAdbdWildcard.isEmpty()) {
            if (propPort > 0 && netstatAdbdWildcard.contains(propPort)) {
                return propPort;
            }
            return netstatAdbdWildcard.iterator().next();
        }

        // 2. Honour getprop service.adb.tls.port if not owned by another named app and either
        // confirmed in /proc/net/tcp* (when /proc is readable) or /proc was unavailable.
        if (propPort > 0 && !netstatNamedOther.contains(propPort)) {
            if (!procLinesSeen || procWildcardShell.contains(propPort)) {
                return propPort;
            }
        }

        // 3. When netstat -p worked, keep only unnamed ('-') wildcard listeners whose socket UID
        // in /proc/net/tcp* is shell (2000) or root (0). SELinux hides adbd's PID/name from shell
        // so adbd appears as '-', whereas other shell-UID app helpers reveal their process name.
        if (hasNetstatPidCol) {
            for (int port : netstatUnnamedWildcard) {
                if (port != EXCLUDED_PORT
                        && !netstatNamedOther.contains(port)
                        && procWildcardShell.contains(port)) {
                    return port;
                }
            }
            return 0;
        }

        // 4. Fallback only when netstat is missing or lacks PID/program info.
        for (int port : procWildcardShell) {
            if (port != EXCLUDED_PORT && !netstatNamedOther.contains(port)) {
                return port;
            }
        }
        return 0;
    }

    /** Returns true if the row carried a PID/Program column. */
    private static boolean parseNetstatListenRow(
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

    private static void parseProcListenRow(String line, Set<Integer> procWildcardShell) {
        String[] parts = line.split("\\s+");
        if (parts.length < 8 || !"0A".equalsIgnoreCase(parts[3])) {
            return;
        }

        int colon = parts[1].indexOf(':');
        if (colon <= 0 || colon >= parts[1].length() - 1) {
            return;
        }

        String hexAddr = parts[1].substring(0, colon);
        if (!isWildcardHexAddr(hexAddr)) {
            return;
        }

        int port = parseHexPort(parts[1].substring(colon + 1));
        if (port <= 0) {
            return;
        }

        int uid = parseIntSafe(parts[7], -1);
        if (uid == UID_SHELL || uid == UID_ROOT) {
            procWildcardShell.add(port);
        }
    }

    private static boolean isWildcardHost(String host) {
        return "0.0.0.0".equals(host)
                || "[::]".equals(host)
                || "::".equals(host)
                || "*".equals(host);
    }

    private static boolean isWildcardHexAddr(String hexAddr) {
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

    private static boolean isAdbdProcess(String proc) {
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

    private static int parseDecimalPort(String s) {
        int port = parseIntSafe(s, -1);
        return (port >= MIN_EPHEMERAL_PORT && port <= MAX_TCP_PORT) ? port : 0;
    }

    private static int parseHexPort(String hex) {
        try {
            int port = Integer.parseInt(hex, 16);
            return (port >= MIN_EPHEMERAL_PORT && port <= MAX_TCP_PORT) ? port : 0;
        } catch (NumberFormatException ignored) {
            return 0;
        }
    }

    private static int parseIntSafe(String s, int fallback) {
        try {
            return Integer.parseInt(s);
        } catch (NumberFormatException ignored) {
            return fallback;
        }
    }
}
