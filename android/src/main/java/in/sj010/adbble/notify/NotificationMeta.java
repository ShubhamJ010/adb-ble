package in.sj010.adbble.notify;

import in.sj010.adbble.transfer.NotifAssets;

import android.app.Notification;
import android.app.Person;
import android.os.Build;
import android.os.Bundle;
import android.os.Parcelable;
import java.util.Map;

final class NotificationMeta {

    private NotificationMeta() {
    }

    static boolean isNoisyCategory(Notification n) {
        String cat = n.category;
        if (cat == null) return false;
        return Notification.CATEGORY_PROMO.equals(cat)
                || Notification.CATEGORY_RECOMMENDATION.equals(cat)
                || Notification.CATEGORY_SERVICE.equals(cat)
                || Notification.CATEGORY_PROGRESS.equals(cat)
                || Notification.CATEGORY_TRANSPORT.equals(cat);
    }

    static Notification.Action findReplyAction(Notification n) {
        if (n.actions == null) return null;
        for (Notification.Action a : n.actions) {
            if (a != null && a.getRemoteInputs() != null && a.getRemoteInputs().length > 0) {
                return a;
            }
        }
        return null;
    }

    static Notification.Action findMarkReadAction(Notification n) {
        if (n.actions == null) return null;
        for (Notification.Action a : n.actions) {
            if (a == null || a.title == null) continue;
            String t = a.title.toString().toLowerCase();
            if (t.contains("mark as read") || t.equals("read") || t.contains("mark read")) {
                return a;
            }
        }
        return null;
    }

    static String extractSenderName(Bundle extras, String fallbackTitle) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            Parcelable[] msgs = extras.getParcelableArray(Notification.EXTRA_MESSAGES);
            if (msgs != null && msgs.length > 0 && msgs[msgs.length - 1] instanceof Bundle) {
                Bundle last = (Bundle) msgs[msgs.length - 1];
                Object personObj = last.getParcelable("sender_person");
                if (personObj instanceof Person && ((Person) personObj).getName() != null) {
                    return ((Person) personObj).getName().toString();
                }
            }
        }
        CharSequence conv = extras.getCharSequence(Notification.EXTRA_CONVERSATION_TITLE);
        if (conv != null && conv.length() > 0) return fallbackTitle;
        return fallbackTitle;
    }

    static int mapPriority(Notification n) {
        if (n.priority >= Notification.PRIORITY_MAX) return 3;
        if (n.priority >= Notification.PRIORITY_HIGH) return 2;
        if (n.priority <= Notification.PRIORITY_LOW) return 0;
        return 1;
    }

    static String mapCategory(Notification n) {
        if (Notification.CATEGORY_CALL.equals(n.category)) return "call";
        if (Notification.CATEGORY_MESSAGE.equals(n.category) || findReplyAction(n) != null) return "msg";
        if (Notification.CATEGORY_TRANSPORT.equals(n.category)) return "media";
        return "generic";
    }

    static String safeStr(CharSequence cs) {
        return cs == null ? "" : cs.toString().trim();
    }

    static String strVal(Map<String, Object> m, String key) {
        if (m == null) return null;
        Object v = m.get(key);
        return v == null ? null : String.valueOf(v);
    }

    static String clamp(String s, int max) {
        if (s == null) return "";
        return s.length() > max ? s.substring(0, max) + "…" : s;
    }

    static String sha1Short(String input) {
        return NotifAssets.sha1Short(input);
    }
}
