package in.sj010.adbble.clipboard;

import java.util.LinkedHashMap;
import java.util.Locale;
import java.util.Map;
import java.util.regex.Pattern;

/**
 * One unified clipboard row: text, link, or image metadata. Immutable once read
 * from {@link ClipboardHistory}; every copy of the same content bumps timestamps
 * and copy count and gets a fresh {@code seq}.
 */
public final class ClipItem {
    public static final int KIND_TEXT = 0;
    public static final int KIND_LINK = 1;
    public static final int KIND_IMAGE = 2;

    public static final int SUBTYPE_PLAIN = 0;
    public static final int SUBTYPE_URL = 1;
    public static final int SUBTYPE_EMAIL = 2;
    public static final int SUBTYPE_PHONE = 3;
    public static final int SUBTYPE_OTP = 4;
    public static final int SUBTYPE_CODE = 5;

    public static final int ORIGIN_PHONE_COPY = 0;
    public static final int ORIGIN_SCREENSHOT = 1;
    public static final int ORIGIN_TILE = 2;
    public static final int ORIGIN_SHARE = 3;
    public static final int ORIGIN_MAC_PUSH = 4;

    private static final Pattern URL_TOKEN = Pattern.compile("^https?://\\S+$", Pattern.CASE_INSENSITIVE);
    private static final Pattern PHONE_TOKEN = Pattern.compile("^\\+?[0-9][0-9 ()\\-]{5,19}$");
    private static final Pattern OTP_TOKEN = Pattern.compile("^\\d{4,8}$");
    private static final Pattern CODE_TOKEN = Pattern.compile("^[A-Za-z0-9][A-Za-z0-9_\\-]{4,31}$");

    public final long seq;
    public final String dedupeKey;
    public final int kind;
    public final int contentSubtype;
    public final int origin;
    public final long firstCopiedAtMs;
    public final long lastCopiedAtMs;
    public final int copyCount;
    public final String textBody;
    public final String previewText;
    public final String mimeType;
    public final long byteSize;
    public final String fileName;
    public final String displayName;
    public final int width;
    public final int height;
    public final String sourceApp;
    public final boolean isSensitive;
    public final boolean isPinned;

    public ClipItem(
            long seq,
            String dedupeKey,
            int kind,
            int contentSubtype,
            int origin,
            long firstCopiedAtMs,
            long lastCopiedAtMs,
            int copyCount,
            String textBody,
            String previewText,
            String mimeType,
            long byteSize,
            String fileName,
            String displayName,
            int width,
            int height,
            String sourceApp,
            boolean isSensitive,
            boolean isPinned
    ) {
        this.seq = seq;
        this.dedupeKey = dedupeKey;
        this.kind = kind;
        this.contentSubtype = contentSubtype;
        this.origin = origin;
        this.firstCopiedAtMs = firstCopiedAtMs;
        this.lastCopiedAtMs = lastCopiedAtMs;
        this.copyCount = copyCount;
        this.textBody = textBody;
        this.previewText = previewText;
        this.mimeType = mimeType;
        this.byteSize = byteSize;
        this.fileName = fileName;
        this.displayName = displayName;
        this.width = width;
        this.height = height;
        this.sourceApp = sourceApp;
        this.isSensitive = isSensitive;
        this.isPinned = isPinned;
    }

    public boolean hasText() {
        return kind != KIND_IMAGE && textBody != null && !textBody.isEmpty();
    }

    public Map<String, Object> toCborMap() {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("s", seq);
        m.put("k", kind);
        m.put("ct", contentSubtype);
        m.put("o", origin);
        m.put("f", firstCopiedAtMs);
        m.put("l", lastCopiedAtMs);
        m.put("c", copyCount);
        if (textBody != null) m.put("tx", textBody);
        if (previewText != null) m.put("p", previewText);
        if (mimeType != null) m.put("m", mimeType);
        m.put("b", byteSize);
        if (fileName != null) m.put("fn", fileName);
        if (displayName != null) m.put("dn", displayName);
        if (width > 0) m.put("w", width);
        if (height > 0) m.put("h", height);
        if (sourceApp != null) m.put("sa", sourceApp);
        m.put("se", isSensitive);
        m.put("pi", isPinned);
        m.put("dk", dedupeKey);
        return m;
    }

    public static int classifyKind(String text) {
        return classifySubtype(text) == SUBTYPE_URL ? KIND_LINK : KIND_TEXT;
    }

    public static int classifySubtype(String text) {
        if (text == null) return SUBTYPE_PLAIN;
        String trimmed = text.trim();
        if (trimmed.isEmpty()) return SUBTYPE_PLAIN;
        if (URL_TOKEN.matcher(trimmed).matches()) return SUBTYPE_URL;
        if (isEmailToken(trimmed)) return SUBTYPE_EMAIL;
        if (OTP_TOKEN.matcher(trimmed).matches()) return SUBTYPE_OTP;
        if (PHONE_TOKEN.matcher(trimmed).matches()
                && digitCount(trimmed) >= 7) return SUBTYPE_PHONE;
        if (CODE_TOKEN.matcher(trimmed).matches()
                && hasLetterAndDigit(trimmed)) {
            return SUBTYPE_CODE;
        }
        return SUBTYPE_PLAIN;
    }

    /**
     * Linear-time equivalent of {@code ^[^\s@]+@[^\s@]+\.[^\s@]+$} so untrusted
     * clipboard text cannot trigger polynomial regex backtracking.
     */
    private static boolean isEmailToken(String text) {
        int at = text.indexOf('@');
        if (at <= 0 || at >= text.length() - 1 || text.indexOf('@', at + 1) >= 0) return false;
        for (int i = 0; i < text.length(); i++) {
            char c = text.charAt(i);
            if (c == ' ' || c == '\t' || c == '\n' || c == '\u000B' || c == '\f' || c == '\r') {
                return false;
            }
        }
        int dot = text.indexOf('.', at + 1);
        while (dot >= 0) {
            if (dot > at + 1 && dot < text.length() - 1) return true;
            dot = text.indexOf('.', dot + 1);
        }
        return false;
    }

    private static int digitCount(String text) {
        int count = 0;
        for (int i = 0; i < text.length(); i++) {
            char c = text.charAt(i);
            if (c >= '0' && c <= '9') count++;
        }
        return count;
    }

    private static boolean hasLetterAndDigit(String text) {
        boolean letter = false;
        boolean digit = false;
        for (int i = 0; i < text.length(); i++) {
            char c = text.charAt(i);
            if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')) {
                letter = true;
            } else if (c >= '0' && c <= '9') {
                digit = true;
            }
            if (letter && digit) return true;
        }
        return false;
    }

    public static boolean detectSensitive(String text, int subtype) {
        if (subtype == SUBTYPE_OTP) return true;
        if (text == null) return false;
        String lower = text.toLowerCase(Locale.US);
        return lower.contains("password")
                || lower.contains("passwd")
                || lower.contains("passcode")
                || lower.contains("secret")
                || lower.contains("api key")
                || lower.contains("api_key")
                || lower.contains("private key")
                || lower.contains("verification code")
                || lower.contains("one-time code")
                || lower.contains("2fa")
                || lower.contains("otp:");
    }

    public static String preview(String text) {
        if (text == null) return "";
        String single = text.replace('\n', ' ').replace('\r', ' ').trim();
        if (single.length() <= 120) return single;
        int cut = 119;
        if (Character.isHighSurrogate(single.charAt(cut - 1))) cut--;
        return single.substring(0, cut) + "…";
    }
}
