package in.sj010.adbble.service;

import in.sj010.adbble.notify.HandoverNotifications;
import in.sj010.adbble.notify.NotificationForwarder;

import android.content.Context;
import android.media.AudioManager;
import android.util.Log;
import android.view.KeyEvent;

/** Owns clipboard handover staging and phone media pause state. */
final class LinkHandover {
    private final LinkController link;

    volatile boolean isScrcpyLive = false;
    volatile String stagedMacHandoverClip = null;
    volatile boolean stagedMacClipNotified = false;
    volatile long lastMacClipReceivedAt = 0;

    LinkHandover(LinkController link) {
        this.link = link;
    }

    void handleClipReceived(String text) {
        if (text == null || text.trim().isEmpty()) return;
        ClipboardController clipboard = link.clipboard;
        clipboard.clearOfflineClip();
        stagedMacHandoverClip = text;
        stagedMacClipNotified = false;
        lastMacClipReceivedAt = System.currentTimeMillis();
        if (clipboard.monitor() != null) {
            clipboard.pull.applyMacClipText(text);
        }
        Log.i(AdbBleService.TAG, "Staged Mac handover clip (" + text.length() + " chars)");
        // A link shared while the Mac is live gets its rich notification right away.
        String trimmed = text.trim();
        if (HandoverNotifications.isLink(trimmed)) {
            stagedMacClipNotified = true;
            link.handoverExecutor.execute(() -> postHandoverNotification(trimmed));
        }
    }

    void setScrcpyLive(boolean live) {
        boolean wasLive = isScrcpyLive;
        isScrcpyLive = live;
        if (wasLive && !live) {
            link.handler.post(this::pausePhoneMedia);
        }
    }

    void pausePhoneMedia() {
        NotificationForwarder nf = NotificationForwarder.getInstance();
        if (nf != null && nf.pauseMedia()) return;
        AudioManager am = (AudioManager) link.context.getSystemService(Context.AUDIO_SERVICE);
        if (am != null && am.isMusicActive()) {
            am.dispatchMediaKeyEvent(new KeyEvent(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_MEDIA_PAUSE));
            am.dispatchMediaKeyEvent(new KeyEvent(KeyEvent.ACTION_UP, KeyEvent.KEYCODE_MEDIA_PAUSE));
        }
    }

    void onMacConnected() {
        stagedMacHandoverClip = null;
    }

    void fireStagedHandoverIfFresh() {
        // Mac sleep / disconnected: hand the staged clip over if it is fresh (< 15 min).
        String staged = stagedMacHandoverClip;
        long clipAge = System.currentTimeMillis() - lastMacClipReceivedAt;
        if (staged != null && !stagedMacClipNotified && clipAge < 15 * 60 * 1000) {
            stagedMacClipNotified = true;
            link.handoverExecutor.execute(() -> postHandoverNotification(staged));
            Log.i(AdbBleService.TAG, "Mac disconnected on sleep -> fired handover notification");
        }
    }

    void postHandoverNotification(String body) {
        HandoverNotifications handover = link.system.handoverNotifications();
        if (handover != null) {
            handover.postText(body, link.macDeviceName);
        }
    }
}
