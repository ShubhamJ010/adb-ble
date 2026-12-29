package in.sj010.adbble.service;

import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Intent;
import android.net.Uri;
import android.util.Log;

abstract class AdbBleServiceStreamIntents extends AdbBleServiceImagePush {
    /** A Mac stream offer was tapped: the Mac learns first, then a player opens. */
    void openStreamFromNotification(Intent intent) {
        sendStreamOpened();
        String link = intent.getStringExtra(EXTRA_STREAM_URL);
        if (link == null || link.isEmpty()) return;
        String mime = intent.getStringExtra(EXTRA_STREAM_MIME);
        String streamTitle = intent.getStringExtra(EXTRA_STREAM_TITLE);
        long posSec = intent.getLongExtra(EXTRA_STREAM_POS, 0);
        Intent open = new Intent(Intent.ACTION_VIEW);
        if (mime == null || mime.isEmpty() || "text/html".equals(mime)) {
            open.setData(android.net.Uri.parse(link));
        } else {
            // Standard external-player intent (MX Player API, adopted
            // verbatim by mpv-android): "position" Int ms + "title".
            // #t= media fragment additionally covers browser/HTML5
            // players. Non-conforming players may ignore all three.
            String data = posSec > 0 ? link + "#t=" + posSec : link;
            open.setDataAndType(android.net.Uri.parse(data), mime);
            if (posSec > 0) {
                open.putExtra("position", (int) (posSec * 1000L));
            }
            if (streamTitle != null && !streamTitle.isEmpty()) {
                open.putExtra("title", streamTitle);
            }
        }
        open.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        try {
            startActivity(open);
        } catch (RuntimeException e) {
            // No handler for this type: the Mac already got 0x0F, nothing to undo.
            Log.w(TAG, "No activity for stream offer", e);
        }
    }
    /** Pair token and one-shot setup flags that ride on the start intent. */
    boolean applySetupExtras(Intent intent) {
        boolean handled = intent.hasExtra(EXTRA_PAIR_TOKEN);
        if (handled) {
            String token = intent.getStringExtra(EXTRA_PAIR_TOKEN);
            if (token != null && token.matches(PAIR_TOKEN_PATTERN)) {
                byte[] tokenBytes = hexToBytes(token);
                boolean unchanged = token.equals(storedPairToken);
                getSharedPreferences(SERVICE_PREFS, MODE_PRIVATE).edit()
                        .putString(KEY_PAIR_TOKEN, token).apply();
                storedPairToken = token;
                storedPairTokenBytes = tokenBytes;
                byte[] staged = pendingPairProof;
                if (staged != null && tokenBytes != null && java.security.MessageDigest.isEqual(tokenBytes, staged)) {
                    macPaired = true;
                    Log.i(TAG, "Pair token stored and matched staged CB04 proof");
                } else if (!unchanged) {
                    macPaired = false;
                    Log.i(TAG, "Pair token stored, waiting for the Mac to prove it over CB04");
                }
            } else {
                Log.w(TAG, "Ignoring malformed pair token from ADB");
            }
        }
        if (intent.getBooleanExtra(EXTRA_REQUEST_SHIZUKU, false)) {
            requestShizukuPermissionFlow();
            handled = true;
        }
        if (intent.getBooleanExtra(EXTRA_FAST_ADVERTISE, false)) {
            if (!isMacConnected && bleServer != null) {
                bleServer.burstAdvertise(5_000L);
            }
            handled = true;
        }
        return handled;
    }
    /** Copy action on a stream offer: stage the link, then close the offer. */
    void copyStreamLink(Intent intent) {
        String link = intent.getStringExtra(EXTRA_COPY_LINK);
        if (link == null || link.isEmpty()) return;
        android.content.ClipboardManager cm =
                (android.content.ClipboardManager) getSystemService(CLIPBOARD_SERVICE);
        if (cm != null) cm.setPrimaryClip(android.content.ClipData.newPlainText("link", link));
        sendStreamDismissed();
        if (handoverNotifications != null) handoverNotifications.cancelStream();
    }
}
