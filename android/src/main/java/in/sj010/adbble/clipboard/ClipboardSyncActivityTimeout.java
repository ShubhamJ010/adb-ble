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
