package in.sj010.adbble.clipboard;

import android.app.Activity;
import android.os.Handler;
import android.os.Looper;

abstract class ClipboardSyncActivityHost extends Activity {
    static final String TAG = "ClipboardSyncActivity";
    public static final String EXTRA_SOURCE = "in.sj010.adbble.CLIP_SOURCE";
    public static final String EXTRA_PULL_ID = "in.sj010.adbble.CLIP_PULL_ID";
    public static final String EXTRA_RELAUNCHED = "in.sj010.adbble.CLIP_RELAUNCHED";
    public static final String EXTRA_PUSH_TEXT = "in.sj010.adbble.CLIP_PUSH_TEXT";
    public static final String EXTRA_PUSH_IMAGE_NAME = "in.sj010.adbble.CLIP_PUSH_IMAGE_NAME";
    public static final String EXTRA_PUSH_IMAGE_MIME = "in.sj010.adbble.CLIP_PUSH_IMAGE_MIME";
    public static final int SOURCE_MAC_PULL = 0;
    public static final int SOURCE_TILE = 1;
    public static final int SOURCE_PUSH = 3;
    public static final int SOURCE_PUSH_IMAGE = 4;
    /** A Mac read times out at 4 s; answer well before that. */
    static final long FOCUS_TIMEOUT_MS = 2500L;
    final Handler handler = new Handler(Looper.getMainLooper());
    boolean wantPull;
    long pendingPullId;
    boolean wantTile;
    String pendingPushText;
    String pendingPushImageName;
    String pendingPushImageMime;
}
