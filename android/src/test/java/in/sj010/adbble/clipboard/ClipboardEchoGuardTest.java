package in.sj010.adbble.clipboard;

public final class ClipboardEchoGuardTest {
    public static void main(String[] args) {
        testTextEchoConsumedOnceAndTrimmed();
        testClearTextIfMatches();
        testShaEchoAndReadOnlyCheck();
        System.out.println("ALL ClipboardEchoGuardTest assertions passed");
    }

    private static void testTextEchoConsumedOnceAndTrimmed() {
        ClipboardEchoGuard guard = ClipboardEchoGuard.get();
        guard.markText("  hello world \n");
        assertTrue(guard.consumeTextEcho("hello world"), "trimmed text matched");
        assertTrue(guard.consumeTextEcho("hello world"), "same Mac push stays suppressed across sleep/wake");
        assertTrue(!guard.consumeTextEcho("different"), "different user clip allowed and clears slot");
        assertTrue(!guard.consumeTextEcho("hello world"), "old slot cleared after different clip");
    }

    private static void testClearTextIfMatches() {
        ClipboardEchoGuard guard = ClipboardEchoGuard.get();
        guard.markText("secret");
        guard.clearTextIfMatches("other");
        assertTrue(guard.consumeTextEcho("secret"), "non-matching clear leaves slot intact");

        guard.markText("retry me");
        guard.clearTextIfMatches("  retry me  ");
        assertTrue(!guard.consumeTextEcho("retry me"), "matching clear drops slot");
    }

    private static void testShaEchoAndReadOnlyCheck() {
        ClipboardEchoGuard guard = ClipboardEchoGuard.get();
        guard.markSha256("AABBCCDD");
        assertTrue(guard.isRecentSha("aabbccdd"), "case-insensitive read-only check");
        assertTrue(guard.consumeShaEcho("aabbccdd"), "consumeShaEcho matches");
        assertTrue(guard.isRecentSha("aabbccdd"), "same Mac image stays suppressed across sleep/wake");
        assertTrue(!guard.consumeShaEcho("11223344"), "different image clears slot");
        assertTrue(!guard.isRecentSha("aabbccdd"), "slot cleared after different image");
    }

    private static void assertTrue(boolean cond, String label) {
        if (!cond) {
            throw new AssertionError("Assertion failed: " + label);
        }
    }
}
