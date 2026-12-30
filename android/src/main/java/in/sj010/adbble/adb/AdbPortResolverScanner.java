package in.sj010.adbble.adb;

import java.util.LinkedHashSet;
import java.util.Set;

final class AdbPortResolverScanner {
    private AdbPortResolverScanner() {}

    static void parseProcListenRow(String line, Set<Integer> procWildcardShell) {
        String[] parts = line.split("\\s+");
        if (parts.length < 8 || !"0A".equalsIgnoreCase(parts[3])) {
            return;
        }

        int colon = parts[1].indexOf(':');
        if (colon <= 0 || colon >= parts[1].length() - 1) {
            return;
        }

        String hexAddr = parts[1].substring(0, colon);
        if (!AdbPortResolverSupport.isWildcardHexAddr(hexAddr)) {
            return;
        }

        int port = AdbPortResolverSupport.parseHexPort(parts[1].substring(colon + 1));
        if (port <= 0) {
            return;
        }

        int uid = AdbPortResolverSupport.parseIntSafe(parts[7], -1);
        if (uid == AdbPortResolverSupport.UID_SHELL || uid == AdbPortResolverSupport.UID_ROOT) {
            procWildcardShell.add(port);
        }
    }
    static Scan scan(String shellOutput) {
        Scan scan = new Scan();
        AdbPortResolverSupport.Section section = AdbPortResolverSupport.Section.NONE;
        for (String rawLine : shellOutput.split("\\r?\\n")) {
            String line = rawLine.trim();
            if (line.isEmpty()) continue;
            if (AdbPortResolverSupport.MARKER_PROP.equals(line)) {
                section = AdbPortResolverSupport.Section.PROP;
                continue;
            }
            if (AdbPortResolverSupport.MARKER_NETSTAT.equals(line)) {
                section = AdbPortResolverSupport.Section.NETSTAT;
                continue;
            }
            if (AdbPortResolverSupport.MARKER_PROC.equals(line)) {
                section = AdbPortResolverSupport.Section.PROC;
                continue;
            }
            switch (section) {
                case PROP: scanPropLine(scan, line); break;
                case NETSTAT: scanNetstatLine(scan, line); break;
                case PROC: scanProcLine(scan, line); break;
                default: break;
            }
        }
        return scan;
    }
    static void scanPropLine(Scan scan, String line) {
        if (scan.propPort != 0) return;
        int parsed = AdbPortResolverSupport.parseDecimalPort(line);
        if (parsed > 0 && parsed != AdbPortResolverSupport.EXCLUDED_PORT) {
            scan.propPort = parsed;
        }
    }
    static void scanNetstatLine(Scan scan, String line) {
        if (line.contains("PID/Program")) {
            scan.hasNetstatPidCol = true;
            return;
        }
        if (AdbPortResolverSupport.parseNetstatListenRow(line, scan.netstatAdbdWildcard,
                scan.netstatUnnamedWildcard, scan.netstatNamedOther)) {
            scan.hasNetstatPidCol = true;
        }
    }
    static void scanProcLine(Scan scan, String line) {
        scan.procLinesSeen = true;
        parseProcListenRow(line, scan.procWildcardShell);
    }
    static int pickNetstatAdbd(Scan scan) {
        if (scan.netstatAdbdWildcard.isEmpty()) return 0;
        if (scan.propPort > 0 && scan.netstatAdbdWildcard.contains(scan.propPort)) {
            return scan.propPort;
        }
        return scan.netstatAdbdWildcard.iterator().next();
    }
    static int pickPropPort(Scan scan) {
        if (scan.propPort <= 0 || scan.netstatNamedOther.contains(scan.propPort)) return 0;
        if (!scan.procLinesSeen || scan.procWildcardShell.contains(scan.propPort)) {
            return scan.propPort;
        }
        return 0;
    }
    static int pickUnnamedWildcard(Scan scan) {
        for (int port : scan.netstatUnnamedWildcard) {
            if (port != AdbPortResolverSupport.EXCLUDED_PORT && !scan.netstatNamedOther.contains(port)
                    && scan.procWildcardShell.contains(port)) {
                return port;
            }
        }
        return 0;
    }
    static int pickProcFallback(Scan scan) {
        for (int port : scan.procWildcardShell) {
            if (port != AdbPortResolverSupport.EXCLUDED_PORT && !scan.netstatNamedOther.contains(port)) {
                return port;
            }
        }
        return 0;
    }
    static final class Scan {
        int propPort = 0;
        boolean hasNetstatPidCol = false;
        boolean procLinesSeen = false;
        final Set<Integer> netstatAdbdWildcard = new LinkedHashSet<>();
        final Set<Integer> netstatUnnamedWildcard = new LinkedHashSet<>();
        final Set<Integer> netstatNamedOther = new LinkedHashSet<>();
        final Set<Integer> procWildcardShell = new LinkedHashSet<>();
    }
}
