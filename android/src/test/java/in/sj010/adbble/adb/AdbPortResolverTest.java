package in.sj010.adbble.adb;

public final class AdbPortResolverTest {
    public static void main(String[] args) {
        testRealOnePlus8TSnapshot();
        testRootedShizukuVisibleAdbd();
        testGetpropHonouredWhenConfirmed();
        testStaleGetpropFallsBackToLiveSocket();
        testGetpropUsedWhenProcUnreadable();
        testSub4096HexPort();
        testAdbWifiOffWithHelperListeningReturnsZero();
        testNetstatUnavailableFallsBackToProcExcludingNamedHelper();
        testNetstatWithoutPidColumnFallsBackToProc();
        testLoopbackOnlyAndExcludedPortRejected();
        System.out.println("ALL AdbPortResolverTest assertions passed");
    }

    private static void testRealOnePlus8TSnapshot() {
        String output = ""
                + "===PROP===\n"
                + "\n"
                + "===NETSTAT===\n"
                + "Proto Recv-Q Send-Q Local Address           Foreign Address         State       PID/Program Name\n"
                + "tcp        0      0 127.0.0.1:35872         0.0.0.0:*               LISTEN      -\n"
                + "tcp6       0      0 [::]:42681              [::]:*                  LISTEN      -\n"
                + "tcp6       0      0 ::ffff:127.0.0.1:13022  [::]:*                  LISTEN      19377/com.catchingnow.andfiles.helper:device_agent\n"
                + "tcp6       0      0 [::]:46888              [::]:*                  LISTEN      -\n"
                + "tcp6       0      0 [::]:12969              [::]:*                  LISTEN      19377/com.catchingnow.andfiles.helper:device_agent\n"
                + "tcp6       0      0 [::]:42571              [::]:*                  LISTEN      -\n"
                + "===PROC===\n"
                + "  12: 0100007F:8C20 00000000:0000 0A 00000000:00000000 00:00000000 00000000 10314 0 428202765\n"
                + "  10: 00000000000000000000000000000000:A6B9 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000 99910115 0 323484828\n"
                + "  22: 0000000000000000FFFF00000100007F:32DE 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000  2000 0 322561385\n"
                + "  38: 00000000000000000000000000000000:B728 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000 10106 0 324376926\n"
                + "  41: 00000000000000000000000000000000:32A9 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000  2000 0 322561384\n"
                + "  43: 00000000000000000000000000000000:A64B 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000  2000 0 393458357\n";
        assertEq(42571, AdbPortResolver.resolve(output), "real OnePlus 8T snapshot");
    }

    private static void testRootedShizukuVisibleAdbd() {
        String output = ""
                + "===PROP===\n"
                + "\n"
                + "===NETSTAT===\n"
                + "Proto Recv-Q Send-Q Local Address           Foreign Address         State       PID/Program Name\n"
                + "tcp6       0      0 [::]:12969              [::]:*                  LISTEN      19377/com.catchingnow.andfiles.helper:device_agent\n"
                + "tcp6       0      0 [::]:42571              [::]:*                  LISTEN      30772/adbd\n"
                + "===PROC===\n"
                + "  41: 00000000000000000000000000000000:32A9 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000  2000 0 322561384\n"
                + "  43: 00000000000000000000000000000000:A64B 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000  2000 0 393458357\n";
        assertEq(42571, AdbPortResolver.resolve(output), "rooted Shizuku visible adbd");
    }

    private static void testGetpropHonouredWhenConfirmed() {
        String output = ""
                + "===PROP===\n"
                + "38475\n"
                + "===NETSTAT===\n"
                + "Proto Recv-Q Send-Q Local Address           Foreign Address         State       PID/Program Name\n"
                + "tcp6       0      0 [::]:38475              [::]:*                  LISTEN      -\n"
                + "===PROC===\n"
                + "  1: 00000000000000000000000000000000:964B 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000  2000 0 111\n";
        assertEq(38475, AdbPortResolver.resolve(output), "getprop confirmed");
    }

    private static void testStaleGetpropFallsBackToLiveSocket() {
        String output = ""
                + "===PROP===\n"
                + "38475\n"
                + "===NETSTAT===\n"
                + "Proto Recv-Q Send-Q Local Address           Foreign Address         State       PID/Program Name\n"
                + "tcp6       0      0 [::]:42571              [::]:*                  LISTEN      -\n"
                + "===PROC===\n"
                + "  1: 00000000000000000000000000000000:A64B 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000  2000 0 111\n";
        assertEq(42571, AdbPortResolver.resolve(output), "stale getprop ignored");
    }

    private static void testGetpropUsedWhenProcUnreadable() {
        String output = ""
                + "===PROP===\n"
                + "38475\n"
                + "===NETSTAT===\n"
                + "===PROC===\n";
        assertEq(38475, AdbPortResolver.resolve(output), "getprop when proc unreadable");
    }

    private static void testSub4096HexPort() {
        // Port 2222 = 0x08AE (zero-padded in /proc/net/tcp)
        String output = ""
                + "===PROP===\n"
                + "===NETSTAT===\n"
                + "Proto Recv-Q Send-Q Local Address           Foreign Address         State       PID/Program Name\n"
                + "tcp        0      0 0.0.0.0:2222            0.0.0.0:*               LISTEN      -\n"
                + "===PROC===\n"
                + "  0: 00000000:08AE 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 12345\n";
        assertEq(2222, AdbPortResolver.resolve(output), "sub-4096 hex port");
    }

    private static void testAdbWifiOffWithHelperListeningReturnsZero() {
        String output = ""
                + "===PROP===\n"
                + "-1\n"
                + "===NETSTAT===\n"
                + "Proto Recv-Q Send-Q Local Address           Foreign Address         State       PID/Program Name\n"
                + "tcp6       0      0 [::]:42681              [::]:*                  LISTEN      -\n"
                + "tcp6       0      0 [::]:12969              [::]:*                  LISTEN      19377/com.catchingnow.andfiles.helper:device_agent\n"
                + "===PROC===\n"
                + "  10: 00000000000000000000000000000000:A6B9 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000 99910115 0 323484828\n"
                + "  41: 00000000000000000000000000000000:32A9 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000  2000 0 322561384\n";
        assertEq(0, AdbPortResolver.resolve(output), "adb_wifi off with helper listening");
    }

    private static void testNetstatUnavailableFallsBackToProcExcludingNamedHelper() {
        String output = ""
                + "===PROP===\n"
                + "===NETSTAT===\n"
                + "===PROC===\n"
                + "  43: 00000000000000000000000000000000:A64B 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000  2000 0 393458357\n";
        assertEq(42571, AdbPortResolver.resolve(output), "proc fallback when netstat missing");
    }

    private static void testNetstatWithoutPidColumnFallsBackToProc() {
        String output = ""
                + "===PROP===\n"
                + "===NETSTAT===\n"
                + "Proto Recv-Q Send-Q Local Address           Foreign Address         State\n"
                + "tcp6       0      0 [::]:42571              [::]:*                  LISTEN\n"
                + "===PROC===\n"
                + "  43: 00000000000000000000000000000000:A64B 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000  2000 0 393458357\n";
        assertEq(42571, AdbPortResolver.resolve(output), "netstat without PID col falls back to proc");
    }

    private static void testLoopbackOnlyAndExcludedPortRejected() {
        String output = ""
                + "===PROP===\n"
                + "51114\n"
                + "===NETSTAT===\n"
                + "Proto Recv-Q Send-Q Local Address           Foreign Address         State       PID/Program Name\n"
                + "tcp        0      0 127.0.0.1:5555          0.0.0.0:*               LISTEN      -\n"
                + "tcp6       0      0 [::]:51114              [::]:*                  LISTEN      -\n"
                + "===PROC===\n"
                + "  0: 0100007F:15B3 00000000:0000 0A 00000000:00000000 00:00000000 00000000  2000 0 111\n"
                + "  1: 00000000000000000000000000000000:C7AA 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000  2000 0 112\n";
        assertEq(0, AdbPortResolver.resolve(output), "loopback and 51114 rejected");
    }

    private static void assertEq(int expected, int actual, String label) {
        if (expected != actual) {
            throw new AssertionError(label + ": expected " + expected + ", got " + actual);
        }
    }
}
