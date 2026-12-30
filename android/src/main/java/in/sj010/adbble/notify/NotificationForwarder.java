package in.sj010.adbble.notify;

import in.sj010.adbble.transfer.NotifAssets;
import in.sj010.adbble.usage.UsageTracker;

import android.service.notification.NotificationListenerService;
import android.service.notification.StatusBarNotification;

import java.util.List;
import java.util.Map;

/**
 * Headless NotificationListenerService bridging top-5 app notifications,
 * inline RemoteInput replies, notification images, contact photos,
 * screen-state gating, DND awareness, calls, battery alerts, and media controls.
 */
public final class NotificationForwarder extends NotificationListenerService {
    static final String TAG = NotificationForwarderState.TAG;
    public static final byte MSG_MEDIA = NotificationForwarderState.MSG_MEDIA;

    private static volatile NotificationForwarder sInstance;

    private final NotificationForwarderState state = new NotificationForwarderState(this);
    private final NotificationForwarderSnapshot snapshot = new NotificationForwarderSnapshot(state);
    private final NotificationForwarderReceivers receivers = new NotificationForwarderReceivers(state, snapshot);
    private final NotificationForwarderPolicy policy = new NotificationForwarderPolicy(state, receivers);
    private final NotificationForwarderRouting routing = new NotificationForwarderRouting(state, snapshot, policy);
    private final NotificationForwarderRemoval removal = new NotificationForwarderRemoval(state, policy, routing);
    private final NotificationForwarderCommands commands =
            new NotificationForwarderCommands(state, routing, removal);

    public static NotificationForwarder getInstance() {
        return sInstance;
    }

    android.os.Handler handler() { return state.handler; }
    java.util.concurrent.ExecutorService worker() { return state.worker; }
    NotifAssets assets() { return state.assets; }
    boolean isForwardingEnabled() { return state.forwardingEnabled; }
    void emitFrame(byte msgType, Object payload) { state.emitFrame(msgType, payload); }

    @Override
    public void onCreate() {
        super.onCreate();
        state.init();
        sInstance = this;
    }

    @Override
    public void onListenerConnected() {
        super.onListenerConnected();
        state.onListenerConnected();
    }

    @Override
    public void onListenerDisconnected() {
        state.onListenerDisconnected();
        super.onListenerDisconnected();
    }

    @Override
    public void onDestroy() {
        sInstance = null;
        state.destroy();
        super.onDestroy();
    }

    @Override
    public void onNotificationPosted(StatusBarNotification sbn) {
        routing.onNotificationPosted(sbn);
    }

    @Override
    public void onNotificationRemoved(StatusBarNotification sbn, RankingMap rankingMap, int reason) {
        removal.onNotificationRemoved(sbn, reason);
    }

    public void materializeNotifImage(String key) { state.materializeNotifImage(key); }
    public void materializeContactPhoto(String hash) { state.materializeContactPhoto(hash); }
    public void materializeAlbumArt(String hash) { state.materializeAlbumArt(hash); }
    public long getYouTubePlaybackPosSec() { return state.getYouTubePlaybackPosSec(); }
    public boolean cancelAllActiveNotifications() { return state.cancelAllActiveNotifications(); }
    public int countVisibleNotifications() { return snapshot.countVisibleNotifications(); }
    public byte[] snapshotNonAllowedActiveCbor(UsageTracker tracker) { return snapshot.snapshotNonAllowedActiveCbor(tracker); }
    public void emitScreenState() { snapshot.emitScreenState(); }
    public void setScreenGateEnabled(boolean enabled) { snapshot.setScreenGateEnabled(enabled); }
    public void setForwardingEnabled(boolean enabled) { receivers.setForwardingEnabled(enabled); }
    public void setDndSyncEnabled(boolean enabled) { receivers.setDndSyncEnabled(enabled); }
    public List<String> getActivePackageHints() { return receivers.getActivePackageHints(); }
    public boolean pauseMedia() { return receivers.pauseMedia(); }
    public void emitCurrentScreenState() { routing.emitCurrentScreenState(); }
    public int getCurrentDndFilter() { return removal.getCurrentDndFilter(); }

    // MARK: - Actions from Mac (Reply / Dismiss / Mark Read / Call / Media)

    public void handleCommandFromMac(byte opcode, Map<String, Object> payload) {
        commands.handleCommandFromMac(opcode, payload);
    }
}
