package in.sj010.adbble.notify;

import android.app.Notification;

final class ActiveNotifRecord {
    final String pkg;
    String lastBodyHash;
    final Notification.Action replyAction;
    final Notification.Action markReadAction;

    ActiveNotifRecord(String pkg, String lastBodyHash,
                      Notification.Action replyAction,
                      Notification.Action markReadAction) {
        this.pkg = pkg;
        this.lastBodyHash = lastBodyHash;
        this.replyAction = replyAction;
        this.markReadAction = markReadAction;
    }
}
