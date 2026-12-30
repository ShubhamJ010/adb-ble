package in.sj010.adbble.clipboard;

import in.sj010.adbble.service.AdbBleService;
import in.sj010.adbble.transfer.ClipImageServer;

import android.app.Activity;
import android.content.Intent;
import android.net.Uri;
import android.os.Bundle;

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
public class ClipboardSyncActivity extends Activity {
    public static final String EXTRA_SOURCE = ClipboardSyncActivityHost.EXTRA_SOURCE;
    public static final String EXTRA_PULL_ID = ClipboardSyncActivityHost.EXTRA_PULL_ID;
    public static final String EXTRA_RELAUNCHED = ClipboardSyncActivityHost.EXTRA_RELAUNCHED;
    public static final String EXTRA_PUSH_TEXT = ClipboardSyncActivityHost.EXTRA_PUSH_TEXT;
    public static final String EXTRA_PUSH_IMAGE_NAME = ClipboardSyncActivityHost.EXTRA_PUSH_IMAGE_NAME;
    public static final String EXTRA_PUSH_IMAGE_MIME = ClipboardSyncActivityHost.EXTRA_PUSH_IMAGE_MIME;
    public static final int SOURCE_MAC_PULL = ClipboardSyncActivityHost.SOURCE_MAC_PULL;
    public static final int SOURCE_TILE = ClipboardSyncActivityHost.SOURCE_TILE;
    public static final int SOURCE_PUSH = ClipboardSyncActivityHost.SOURCE_PUSH;
    public static final int SOURCE_PUSH_IMAGE = ClipboardSyncActivityHost.SOURCE_PUSH_IMAGE;

    private final ClipboardSyncActivityHost host = new ClipboardSyncActivityHost(this);
    private final ClipboardSyncActivityDelivery delivery = new ClipboardSyncActivityDelivery(host);
    private final ClipboardSyncActivityIntents intents = new ClipboardSyncActivityIntents(host, delivery);
    private final ClipboardSyncActivityTimeout timeout = new ClipboardSyncActivityTimeout(host, delivery, intents);
    private final ClipboardSyncActivityShare share = new ClipboardSyncActivityShare(host, delivery, intents);
    private final ClipboardSyncActivityImagePush imagePush =
            new ClipboardSyncActivityImagePush(host, delivery, intents, timeout, share);

    void handleIntent(Intent intent) {
        if (intent == null) {
            if (!intents.hasPendingWork()) intents.finishNow();
            return;
        }
        String action = intent.getAction();
        // Share-sheet payloads arrive directly in the intent, independent of focus work.
        if (Intent.ACTION_SEND_MULTIPLE.equals(action)) {
            handleSendMultiple(intent);
            return;
        }
        if (Intent.ACTION_SEND.equals(action)) {
            handleSend(intent);
            return;
        }
        handleLocalIntent(intent);
    }
    private void handleSendMultiple(Intent intent) {
        List<Uri> uris = intents.extractSharedUris(intent);
        if (uris.isEmpty()) {
            delivery.toast("Nothing to send");
        } else {
            // A batch is never the clipboard path: it goes to the ghost flow.
            share.deliverShare(uris, intent.getType());
        }
        if (!intents.hasPendingWork()) intents.finishNow();
    }
    private void handleSend(Intent intent) {
        Uri shared = intents.extractSharedUri(intent);
        if (shared != null) {
            deliverSharedUri(shared, intent.getType());
        } else {
            CharSequence extra = intent.getCharSequenceExtra(Intent.EXTRA_TEXT);
            delivery.deliverManual(extra != null ? extra.toString() : null, "Nothing to send", true);
        }
        if (!intents.hasPendingWork()) intents.finishNow();
    }
    private void deliverSharedUri(Uri shared, String type) {
        String mime = share.resolveMime(shared, type);
        long size = share.shareSize(shared);
        // ADR-008: single image <= 12 MB uses clipboard only when opted in.
        if (ClipboardSyncActivityShare.isImageMime(mime) && size > 0 && size <= ClipImageServer.MAX_IMAGE_BYTES
                && AdbBleService.isAutoCopySharedImageEnabled(this)) {
            imagePush.deliverManualImage(shared, mime, "Nothing to send", true);
        } else {
            share.deliverShare(Collections.singletonList(shared), type);
        }
    }
    private void handleLocalIntent(Intent intent) {
        int src = intent.getIntExtra(EXTRA_SOURCE, SOURCE_TILE);
        if (isFinishing()) {
            finishForRelaunch(intent, src);
            return;
        }
        storePendingIntent(intent, src);
        if (!intents.hasPendingWork()) {
            intents.finishNow();
            return;
        }
        host.handler.removeCallbacks(timeout.focusTimeout);
        host.handler.postDelayed(timeout.focusTimeout, ClipboardSyncActivityHost.FOCUS_TIMEOUT_MS);
        if (hasWindowFocus()) {
            imagePush.runPendingWork();
        }
    }
    private void finishForRelaunch(Intent intent, int src) {
        if (!intent.getBooleanExtra(EXTRA_RELAUNCHED, false)) {
            AdbBleService.relaunchClipSyncActivity(this, intent);
        } else if (src == SOURCE_MAC_PULL) {
            intents.completePull(intent.getLongExtra(EXTRA_PULL_ID, 0L), null);
        }
    }
    private void storePendingIntent(Intent intent, int src) {
        if (src == SOURCE_PUSH) {
            String text = intent.getStringExtra(EXTRA_PUSH_TEXT);
            if (text != null && !text.trim().isEmpty()) {
                host.pendingPushText = text;
                host.pendingPushImageName = null;
                host.pendingPushImageMime = null;
            }
        } else if (src == SOURCE_PUSH_IMAGE) {
            String name = intent.getStringExtra(EXTRA_PUSH_IMAGE_NAME);
            if (name != null && !name.isEmpty()) {
                host.pendingPushImageName = name;
                host.pendingPushImageMime = intent.getStringExtra(EXTRA_PUSH_IMAGE_MIME);
                host.pendingPushText = null;
            }
        } else if (src == SOURCE_MAC_PULL) {
            host.wantPull = true;
            host.pendingPullId = intent.getLongExtra(EXTRA_PULL_ID, 0L);
        } else {
            host.wantTile = true;
        }
    }
    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        intents.disableAnimations();
        handleIntent(getIntent());
    }
    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        handleIntent(intent);
    }
    @Override
    public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        if (hasFocus) {
            imagePush.runPendingWork();
        }
    }
    @Override
    protected void onDestroy() {
        share.onDestroy();
        super.onDestroy();
    }
}
