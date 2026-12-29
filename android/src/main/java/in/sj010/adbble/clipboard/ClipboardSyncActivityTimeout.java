package in.sj010.adbble.clipboard;

import android.util.Log;

abstract class ClipboardSyncActivityTimeout extends ClipboardSyncActivityIntents {
    void onFocusTimeout() {
        if (!hasPendingWork()) return;
        boolean doPull = wantPull;
        long pullId = pendingPullId;
        boolean hadPush = pendingPushText != null || pendingPushImageName != null;
        clearPendingWork();

        if (doPull) {
            completePull(pullId, null);
        }
        if (hadPush) {
            Log.w(TAG, "Window focus timed out; Mac clip left unapplied");
        } else {
            Log.w(TAG, "Window focus timed out; answering from cache");
        }
        finishNow();
    }
    final Runnable focusTimeout = this::onFocusTimeout;
}
