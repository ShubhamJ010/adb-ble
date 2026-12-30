package in.sj010.adbble.clipboard;

import in.sj010.adbble.notify.HandoverNotifications;
import in.sj010.adbble.notify.NotificationForwarder;
import in.sj010.adbble.service.AdbBleService;
import in.sj010.adbble.service.ServiceIo;

import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
import android.content.Intent;
import android.net.Uri;
import android.os.SystemClock;
import android.util.Log;

import java.io.File;

/** Owns Mac pull routing, focus-reader intents and phone clipboard writes. */
public final class ClipboardPull {
    private final ClipboardController c;

    ClipboardPull(ClipboardController c) {
        this.c = c;
    }

    void clearFreshClipRequest() {
        c.activePullId = 0L;
        c.pendingPullAnswer = null;
    }

    boolean launchClipPull(long pullId) {
        Intent intent = new Intent(c.context, ClipboardSyncActivity.class)
                .putExtra(ClipboardSyncActivity.EXTRA_SOURCE, ClipboardSyncActivity.SOURCE_MAC_PULL)
                .putExtra(ClipboardSyncActivity.EXTRA_PULL_ID, pullId);
        return startClipSyncActivity(intent, "Clipboard pull skipped");
    }

    /**
     * Tier routing for a Mac pull (a CB01 read), invoked off the BLE binder
     * thread. Tier 1 synchronously refreshes Shizuku; if unhooked or its binder
     * just died, Tier 2 parks the read for the focus reader.
     */
    void requestFreshClip(Runnable onCacheRefreshed) {
        String pending = c.pendingOfflineClip;
        if (pending != null) {
            c.pendingOfflineClip = null;
            c.pendingOfflineClipItem = null;
            c.offlineClipGuardUntilMs = 0L;
            onCacheRefreshed.run();
            return;
        }
        long guardUntil = c.offlineClipGuardUntilMs;
        if (guardUntil > 0L) {
            if (SystemClock.elapsedRealtime() <= guardUntil) {
                onCacheRefreshed.run();
                return;
            }
            c.offlineClipGuardUntilMs = 0L;
        }
        if (c.clipboardMonitor != null && c.clipboardMonitor.refreshNowSync()) {
            onCacheRefreshed.run();
            return;
        }
        long pullId = c.pullSeq.incrementAndGet();
        c.activePullId = pullId;
        c.pendingPullAnswer = onCacheRefreshed;
        if (!launchClipPull(pullId)) {
            if (c.activePullId == pullId) {
                c.activePullId = 0L;
                c.pendingPullAnswer = null;
            }
            onCacheRefreshed.run();
        }
    }

    void openClipWriteReader(String text) {
        if (text == null || text.trim().isEmpty()) return;
        Intent intent = new Intent(c.context, ClipboardSyncActivity.class)
                .putExtra(ClipboardSyncActivity.EXTRA_SOURCE, ClipboardSyncActivity.SOURCE_PUSH)
                .putExtra(ClipboardSyncActivity.EXTRA_PUSH_TEXT, text);
        if (startClipSyncActivity(intent, "Mac clip not applied")) {
            Log.i(AdbBleService.TAG, "Mac clip handed to the focus reader");
        }
    }

    /**
     * Mac -> Android: the clip the Mac wrote. Shizuku applies it as shell; with
     * Shizuku down the focus reader writes it while it holds the window.
     */
    public void applyMacClipText(String text) {
        c.clipboardMonitor.setClipboardText(text, () -> openClipWriteReader(text));
    }

    void openImageWriteReader(File imageFile, String mimeType) {
        if (imageFile == null || !imageFile.exists()) return;
        Intent intent = new Intent(c.context, ClipboardSyncActivity.class)
                .putExtra(ClipboardSyncActivity.EXTRA_SOURCE, ClipboardSyncActivity.SOURCE_PUSH_IMAGE)
                .putExtra(ClipboardSyncActivity.EXTRA_PUSH_IMAGE_NAME, imageFile.getName())
                .putExtra(ClipboardSyncActivity.EXTRA_PUSH_IMAGE_MIME, mimeType);
        if (startClipSyncActivity(intent, "Mac image clip not applied")) {
            Log.i(AdbBleService.TAG, "Mac image handed to the focus reader");
        }
    }

    /**
     * Same-app fallback for Android -> Mac: when the user copies a YouTube
     * watch/youtu.be URL while a YouTube app session is active, attach `?t=Ns`
     * to the outgoing copy only (phone clipboard stays untouched).
     */
    ClipItem maybeStampYouTubeLink(ClipItem item) {
        if (item == null || item.textBody == null) return item;
        String text = item.textBody.trim();
        if (!HandoverNotifications.isLink(text)) return item;
        NotificationForwarder nf = NotificationForwarder.getInstance();
        long posSec = nf != null ? nf.getYouTubePlaybackPosSec() : 0;
        if (posSec <= 5) return item;
        try {
            Uri uri = Uri.parse(text);
            String host = uri.getHost() != null ? uri.getHost().toLowerCase(java.util.Locale.US) : "";
            String path = uri.getPath() != null ? uri.getPath() : "";
            boolean isYt = "youtu.be".equals(host) || (host.contains("youtube.com") && path.startsWith("/watch"));
            if (!isYt) return item;
            Uri.Builder b = uri.buildUpon().clearQuery();
            for (String key : uri.getQueryParameterNames()) {
                if ("t".equals(key)) continue;
                for (String val : uri.getQueryParameters(key)) {
                    b.appendQueryParameter(key, val);
                }
            }
            b.appendQueryParameter("t", posSec + "s");
            String stamped = b.build().toString();
            return new ClipItem(
                    item.seq, item.dedupeKey, item.kind, item.contentSubtype, item.origin,
                    item.firstCopiedAtMs, item.lastCopiedAtMs, item.copyCount, stamped,
                    item.previewText, item.mimeType, item.byteSize, item.fileName,
                    item.displayName, item.width, item.height, item.sourceApp,
                    item.isSensitive, item.isPinned);
        } catch (RuntimeException e) {
            return item;
        }
    }

    /** Called by the reader once it holds the clip, or with null when it failed. */
    public void completeFreshClip(long pullId, String text) {
        if (text != null) c.manual.recordClipInHistory(text, ClipItem.ORIGIN_PHONE_COPY);
        if (pullId != c.activePullId) return;
        c.activePullId = 0L;
        Runnable answer = c.pendingPullAnswer;
        c.pendingPullAnswer = null;
        if (answer != null) {
            try {
                ServiceIo.runOnIo(c.ioExecutor, answer);
            } catch (Throwable ignored) {}
        }
    }

    public void setClipText(String text) {
        ClipboardManager cm = (ClipboardManager) c.context.getSystemService(Context.CLIPBOARD_SERVICE);
        if (cm != null && text != null) {
            cm.setPrimaryClip(ClipData.newPlainText("text", text));
        }
    }

    public void applyClipImage(Intent intent) {
        Log.i(AdbBleService.TAG, "SET_CLIP_IMAGE action received");
        String uriStr = intent.getStringExtra("uri");
        String pathStr = intent.getStringExtra("path");
        String mime = intent.getStringExtra("mime");
        if (mime == null) mime = "image/jpeg";
        if (uriStr != null && c.clipboardMonitor != null) {
            c.clipboardMonitor.setClipboardUri(Uri.parse(uriStr), mime);
        } else if (pathStr != null && c.clipboardMonitor != null) {
            c.clipboardMonitor.setClipboardFileOrUri(new File(pathStr), mime);
        }
    }

    public void applyAutoSyncScreenshots(boolean enabled) {
        if (c.clipboardMonitor != null) {
            c.clipboardMonitor.setAutoSyncScreenshots(enabled);
            c.host.syncImageServerState();
        }
    }

    boolean startClipSyncActivity(Intent intent, String failReason) {
        return c.manual.startClipSyncActivity(intent, failReason);
    }
}
