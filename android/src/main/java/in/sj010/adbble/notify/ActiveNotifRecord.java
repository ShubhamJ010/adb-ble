package in.sj010.adbble.notify;

import android.service.notification.StatusBarNotification;

final class ActiveNotifRecord {
    final StatusBarNotification sbn;
    String lastBodyHash;

    ActiveNotifRecord(StatusBarNotification sbn, String lastBodyHash) {
        this.sbn = sbn;
        this.lastBodyHash = lastBodyHash;
    }
}
