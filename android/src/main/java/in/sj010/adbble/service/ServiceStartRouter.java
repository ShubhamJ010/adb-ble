package in.sj010.adbble.service;

import in.sj010.adbble.adb.EndpointController;
import in.sj010.adbble.ble.LinkController;
import in.sj010.adbble.clipboard.ClipboardController;
import in.sj010.adbble.transfer.TransferController;

import android.app.Service;
import android.content.Intent;
import android.util.Log;

import java.util.concurrent.ExecutorService;

/** Routes {@link AdbBleService#onStartCommand} intents to the owning collaborators. */
final class ServiceStartRouter {
    private final AdbBleService service;
    private final ExecutorService ioExecutor;
    private final StreamIntentHandler streamIntents;
    private final SystemController system;
    private final LinkController link;
    private final ClipboardController clipboard;
    private final TransferController transfer;
    private final EndpointController endpoint;

    ServiceStartRouter(AdbBleService service, ExecutorService ioExecutor,
                       StreamIntentHandler streamIntents, SystemController system,
                       LinkController link, ClipboardController clipboard,
                       TransferController transfer, EndpointController endpoint) {
        this.service = service;
        this.ioExecutor = ioExecutor;
        this.streamIntents = streamIntents;
        this.system = system;
        this.link = link;
        this.clipboard = clipboard;
        this.transfer = transfer;
        this.endpoint = endpoint;
    }

    int handle(Intent intent) {
        if (intent != null && AdbBleService.ACTION_STREAM_OPEN.equals(intent.getAction())) {
            streamIntents.openStreamFromNotification(intent);
            return Service.START_STICKY;
        }
        if (intent != null && AdbBleService.ACTION_COPY_LINK.equals(intent.getAction())) {
            streamIntents.copyStreamLink(intent);
            return Service.START_STICKY;
        }
        if (intent != null && AdbBleService.ACTION_MAC_MEDIA_CMD.equals(intent.getAction())) {
            link.frames.sendMacMediaCommand(intent.getStringExtra(AdbBleService.EXTRA_MAC_MEDIA_CMD));
            return Service.START_STICKY;
        }
        boolean handledSetupExtra = intent != null && streamIntents.applySetupExtras(intent);
        if (intent != null && (AdbBleService.ACTION_FORCE_STOP_RESTART.equals(intent.getAction())
                || AdbBleService.ACTION_RESTART.equals(intent.getAction()))) {
            Log.i(AdbBleService.TAG, "Restart action received, force stopping and restarting...");
            SystemController.forceStopAndRestart(service);
            return Service.START_NOT_STICKY;
        }
        boolean handledAction = intent != null && applyStateAction(intent);
        if (!handledAction && !handledSetupExtra && link.isMacConnected()) {
            endpoint.refreshEndpointAsync(false);
        }
        return Service.START_STICKY;
    }

    /** Action-only intents from tiles, share sheets and other apps. */
    private boolean applyStateAction(Intent intent) {
        String action = intent.getAction();
        if (action == null) return false;
        if (AdbBleService.ACTION_REQUEST_SHIZUKU_PERM.equals(action)) {
            system.shizuku.requestPermissionFlow();
        } else if (AdbBleService.ACTION_STAGE_SHARE.equals(action)) {
            transfer.stagePendingShare();
        } else if (AdbBleService.ACTION_CANCEL_SHARE.equals(action)) {
            ServiceIo.runOnIo(ioExecutor, transfer::cancelShare);
        } else if (AdbBleService.ACTION_CANCEL_INCOMING.equals(action)) {
            transfer.uploads.cancel(transfer.servers);
        } else if ("SET_CLIP".equals(action)) {
            clipboard.pull.setClipText(intent.getStringExtra("text"));
        } else if (action.endsWith("SET_CLIP_IMAGE")) {
            clipboard.pull.applyClipImage(intent);
        } else if (action.endsWith("SET_AUTO_SYNC_SCREENSHOTS")) {
            clipboard.pull.applyAutoSyncScreenshots(intent.getBooleanExtra("enabled", false));
        } else {
            return false;
        }
        return true;
    }
}
