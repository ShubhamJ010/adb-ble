package in.sj010.adbble.service;

import in.sj010.adbble.ble.LinkPairing;

import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
import android.content.Intent;
import android.net.Uri;
import android.util.Log;

/**
 * Handles stream offers and one-shot setup extras carried by service start
 * intents. Runs on the main thread, like the start commands that call it.
 */
final class StreamIntentHandler {
    private static final String TAG = "AdbBleService";

    /** Narrow surface of the service that stream and setup intents need. */
    interface Host {
        boolean isMacConnected();

        void sendStreamOpened();

        void sendStreamDismissed();

        void requestShizukuPermissionFlow();

        void burstAdvertise();

        void cancelHandoverStream();

        String storedPairToken();

        byte[] pendingPairProof();

        void storePairToken(String token, byte[] tokenBytes);

        void setMacPaired(boolean paired);
    }

    private final Context context;
    private final Host host;

    StreamIntentHandler(Context context, Host host) {
        this.context = context;
        this.host = host;
    }

    /** A Mac stream offer was tapped: the Mac learns first, then a player opens. */
    void openStreamFromNotification(Intent intent) {
        host.sendStreamOpened();
        String link = intent.getStringExtra(AdbBleService.EXTRA_STREAM_URL);
        if (link == null || link.isEmpty()) return;
        String mime = intent.getStringExtra(AdbBleService.EXTRA_STREAM_MIME);
        String streamTitle = intent.getStringExtra(AdbBleService.EXTRA_STREAM_TITLE);
        long posSec = intent.getLongExtra(AdbBleService.EXTRA_STREAM_POS, 0);
        Intent open = new Intent(Intent.ACTION_VIEW);
        if (mime == null || mime.isEmpty() || "text/html".equals(mime)) {
            open.setData(Uri.parse(link));
        } else {
            // Standard external-player intent (MX Player API, adopted
            // verbatim by mpv-android): "position" Int ms + "title".
            // #t= media fragment additionally covers browser/HTML5
            // players. Non-conforming players may ignore all three.
            String data = posSec > 0 ? link + "#t=" + posSec : link;
            open.setDataAndType(Uri.parse(data), mime);
            if (posSec > 0) {
                open.putExtra("position", (int) (posSec * 1000L));
            }
            if (streamTitle != null && !streamTitle.isEmpty()) {
                open.putExtra("title", streamTitle);
            }
        }
        open.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        try {
            context.startActivity(open);
        } catch (RuntimeException e) {
            // No handler for this type: the Mac already got 0x0F, nothing to undo.
            Log.w(TAG, "No activity for stream offer", e);
        }
    }

    /** Pair token and one-shot setup flags that ride on the start intent. */
    boolean applySetupExtras(Intent intent) {
        boolean handled = intent.hasExtra(AdbBleService.EXTRA_PAIR_TOKEN);
        if (handled) {
            String token = intent.getStringExtra(AdbBleService.EXTRA_PAIR_TOKEN);
            if (token != null && token.matches(AdbBleService.PAIR_TOKEN_PATTERN)) {
                byte[] tokenBytes = LinkPairing.hexToBytes(token);
                boolean unchanged = token.equals(host.storedPairToken());
                context.getSharedPreferences(AdbBleService.SERVICE_PREFS, Context.MODE_PRIVATE)
                        .edit()
                        .putString(AdbBleService.KEY_PAIR_TOKEN, token)
                        .apply();
                host.storePairToken(token, tokenBytes);
                byte[] staged = host.pendingPairProof();
                if (staged != null && tokenBytes != null && java.security.MessageDigest.isEqual(tokenBytes, staged)) {
                    host.setMacPaired(true);
                    Log.i(TAG, "Pair token stored and matched staged CB04 proof");
                } else if (!unchanged) {
                    host.setMacPaired(false);
                    Log.i(TAG, "Pair token stored, waiting for the Mac to prove it over CB04");
                }
            } else {
                Log.w(TAG, "Ignoring malformed pair token from ADB");
            }
        }
        if (intent.getBooleanExtra(AdbBleService.EXTRA_REQUEST_SHIZUKU, false)) {
            host.requestShizukuPermissionFlow();
            handled = true;
        }
        if (intent.getBooleanExtra(AdbBleService.EXTRA_FAST_ADVERTISE, false)) {
            if (!host.isMacConnected()) {
                host.burstAdvertise();
            }
            handled = true;
        }
        return handled;
    }

    /** Copy action on a stream offer: stage the link, then close the offer. */
    void copyStreamLink(Intent intent) {
        String link = intent.getStringExtra(AdbBleService.EXTRA_COPY_LINK);
        if (link == null || link.isEmpty()) return;
        ClipboardManager cm =
                (ClipboardManager) context.getSystemService(Context.CLIPBOARD_SERVICE);
        if (cm != null) cm.setPrimaryClip(ClipData.newPlainText("link", link));
        host.sendStreamDismissed();
        host.cancelHandoverStream();
    }
}
