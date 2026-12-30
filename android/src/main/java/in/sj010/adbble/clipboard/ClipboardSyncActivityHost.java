package in.sj010.adbble.clipboard;

import android.app.Activity;
import android.os.Handler;
import android.os.Looper;

final class ClipboardSyncActivityHost {
    static final String TAG = "ClipboardSyncActivity";
    static final String EXTRA_SOURCE = "in.sj010.adbble.CLIP_SOURCE";
    static final String EXTRA_PULL_ID = "in.sj010.adbble.CLIP_PULL_ID";
    static final String EXTRA_RELAUNCHED = "in.sj010.adbble.CLIP_RELAUNCHED";
    static final String EXTRA_PUSH_TEXT = "in.sj010.adbble.CLIP_PUSH_TEXT";
    static final String EXTRA_PUSH_IMAGE_NAME = "in.sj010.adbble.CLIP_PUSH_IMAGE_NAME";
    static final String EXTRA_PUSH_IMAGE_MIME = "in.sj010.adbble.CLIP_PUSH_IMAGE_MIME";
    static final int SOURCE_MAC_PULL = 0;
    static final int SOURCE_TILE = 1;
    static final int SOURCE_PUSH = 3;
    static final int SOURCE_PUSH_IMAGE = 4;
    /** A Mac read times out at 4 s; answer well before that. */
    static final long FOCUS_TIMEOUT_MS = 2500L;

    final Activity activity;
    final Handler handler = new Handler(Looper.getMainLooper());
    boolean wantPull;
    long pendingPullId;
    boolean wantTile;
    String pendingPushText;
    String pendingPushImageName;
    String pendingPushImageMime;

    ClipboardSyncActivityHost(Activity activity) {
        this.activity = activity;
    }
}
