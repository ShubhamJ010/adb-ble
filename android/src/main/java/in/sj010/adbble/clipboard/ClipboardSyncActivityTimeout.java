package in.sj010.adbble.clipboard;

import android.util.Log;

final class ClipboardSyncActivityTimeout {
    private final ClipboardSyncActivityHost host;
    private final ClipboardSyncActivityDelivery delivery;
    private final ClipboardSyncActivityIntents intents;

    ClipboardSyncActivityTimeout(ClipboardSyncActivityHost host,
                                 ClipboardSyncActivityDelivery delivery,
                                 ClipboardSyncActivityIntents intents) {
        this.host = host;
        this.delivery = delivery;
        this.intents = intents;
    }

    void onFocusTimeout() {
        if (!intents.hasPendingWork()) return;
        boolean doPull = host.wantPull;
        long pullId = host.pendingPullId;
        boolean hadPush = host.pendingPushText != null || host.pendingPushImageName != null;
        delivery.clearPendingWork();

        if (doPull) {
            intents.completePull(pullId, null);
        }
        if (hadPush) {
            Log.w(ClipboardSyncActivityHost.TAG, "Window focus timed out; Mac clip left unapplied");
        } else {
            Log.w(ClipboardSyncActivityHost.TAG, "Window focus timed out; answering from cache");
        }
        intents.finishNow();
    }
    final Runnable focusTimeout = this::onFocusTimeout;
}
