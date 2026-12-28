package in.sj010.adbble.clipboard;

import in.sj010.adbble.provider.ClipFileProvider;
import in.sj010.adbble.service.AdbBleService;
import in.sj010.adbble.transfer.ClipImageServer;
import in.sj010.adbble.transfer.ShareStore;

import android.app.Activity;
import android.content.ClipData;
import android.content.ClipDescription;
import android.content.ClipboardManager;
import android.content.ContentResolver;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.pm.ProviderInfo;
import android.graphics.BitmapFactory;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Environment;
import android.os.Handler;
import android.os.Looper;
import android.os.Process;
import android.util.Log;
import android.widget.Toast;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.InputStream;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;

/**
 * The non-privileged way to read the Android clipboard: get window focus, read,
 * finish. Android 10+ only serves the clipboard to a focused app, so this
 * transparent activity is the Tier 2 reader behind the Mac pull.
 *
 * It is also the single landing spot for the manual doors — the Quick Settings
 * tile and the system share sheet — because both are the same read/send path
 * with a different way in.
 *
 * The same focus window writes the other direction: a Mac clip that Shizuku
 * could not apply lands here and is written by the focused window instead.
 */
abstract class ClipboardSyncActivityHost extends Activity  {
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
