package in.sj010.adbble.adb;

/**
 * Pure parser for the shell snapshot used by {@link AdbWifi#queryAdbPortViaShizuku()}.
 *
 * <p>Resolves the listening wireless-ADB port while rejecting unrelated shell-UID daemons
 * (e.g. file-manager helpers listening on loopback or named wildcard sockets) and other
 * unnamed wildcard listeners running under non-ADB UIDs.
 */
final class AdbPortResolver {
    static final String PORT_QUERY_CMD = AdbPortResolverSupport.PORT_QUERY_CMD;

    static int resolve(String shellOutput) {
        if (shellOutput == null || shellOutput.isEmpty()) {
            return 0;
        }
        AdbPortResolverScanner.Scan scan = AdbPortResolverScanner.scan(shellOutput);
        // 1. Highest confidence: netstat directly attributed a wildcard LISTEN socket to adbd
        // (e.g. when Shizuku runs as root or SELinux permits reading adbd's /proc/<pid>/fd).
        int port = AdbPortResolverScanner.pickNetstatAdbd(scan);
        if (port != 0) return port;
        // 2. Honour getprop service.adb.tls.port if not owned by another named app and either
        // confirmed in /proc/net/tcp* (when /proc is readable) or /proc was unavailable.
        port = AdbPortResolverScanner.pickPropPort(scan);
        if (port != 0) return port;
        // 3. When netstat -p worked, keep only unnamed ('-') wildcard listeners whose socket UID
        // in /proc/net/tcp* is shell (2000) or root (0). SELinux hides adbd's PID/name from shell
        // so adbd appears as '-', whereas other shell-UID app helpers reveal their process name.
        if (scan.hasNetstatPidCol) {
            return AdbPortResolverScanner.pickUnnamedWildcard(scan);
        }
        // 4. Fallback only when netstat is missing or lacks PID/program info.
        return AdbPortResolverScanner.pickProcFallback(scan);
    }
    private AdbPortResolver() {}
}
