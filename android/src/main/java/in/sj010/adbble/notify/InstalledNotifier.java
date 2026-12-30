package in.sj010.adbble.notify;

import android.content.Intent;
import android.util.Log;

import in.sj010.adbble.notify.HandoverNotificationsPreview.Banner;

/** Install-result banner. Posts through the host's one `post` path. */
final class InstalledNotifier {
    private final HandoverNotificationsSupport support;
    private final HandoverNotificationsPreview preview;

    InstalledNotifier(HandoverNotificationsSupport support, HandoverNotificationsPreview preview) {
        this.support = support;
        this.preview = preview;
    }

    /**
     * One banner when an install finishes on the phone (the Mac installs
     * silently from the desk; Android itself confirms). Tapping opens the
     * newly installed app when it has a launcher entry.
     */
    void postInstalled(String label, boolean replacing, String pkg, String macName) {
        if (label == null || label.isEmpty()) return;
        String text = replacing ? "Updated" : "Installed";
        Banner banner = new Banner(label, text, text).sub(macName);
        if (pkg != null) {
            try {
                Intent launch = support.context.getPackageManager().getLaunchIntentForPackage(pkg);
                if (launch != null) banner.open(preview.activityPending(7, launch));
            } catch (RuntimeException e) {
                // No launcher entry: the banner still confirms the install.
                Log.w(HandoverNotificationsSupport.TAG, "Launcher lookup failed for " + pkg, e);
            }
        }
        preview.post(banner, HandoverNotificationsSupport.INSTALLED_ID, "installed");
    }
}
