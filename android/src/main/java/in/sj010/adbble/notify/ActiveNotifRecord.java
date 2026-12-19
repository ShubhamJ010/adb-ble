package in.sj010.adbble.notify;

import android.app.Notification;
import android.app.PendingIntent;

final class ActiveNotifRecord {
    final String pkg;
    String lastBodyHash;
    final Notification.Action replyAction;
    final Notification.Action markReadAction;
    final PendingIntent contentIntent;

    ActiveNotifRecord(String pkg, String lastBodyHash,
                      Notification.Action replyAction,
                      Notification.Action markReadAction,
                      PendingIntent contentIntent) {
        this.pkg = pkg;
        this.lastBodyHash = lastBodyHash;
        this.replyAction = replyAction;
        this.markReadAction = markReadAction;
        this.contentIntent = contentIntent;
    }
}
