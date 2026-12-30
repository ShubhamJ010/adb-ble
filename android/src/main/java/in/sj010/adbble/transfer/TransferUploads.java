package in.sj010.adbble.transfer;

import in.sj010.adbble.ble.LinkNotificationPresenter;
import in.sj010.adbble.service.AdbBleService;

/** Owns Mac -> phone PUT progress mirrored on the ongoing card. */
public final class TransferUploads {
    private final LinkNotificationPresenter notifications;

    volatile boolean incomingActive;
    volatile long incomingReceived;
    volatile long incomingTotal;
    volatile boolean incomingAppShare;

    TransferUploads(LinkNotificationPresenter notifications) {
        this.notifications = notifications;
    }

    public boolean isIncomingActive() { return incomingActive; }
    public long incomingReceived() { return incomingReceived; }
    public long incomingTotal() { return incomingTotal; }

    void handleUploadStart(long total, boolean appShare) {
        // The next file of the same batch: keep the count, hold the banner.
        notifications.holdReceivedBanner();
        incomingTotal = total;
        incomingReceived = 0;
        incomingAppShare = appShare;
        // A tiny file lands before the card could even be read.
        incomingActive = total >= AdbBleService.INCOMING_CARD_MIN_BYTES;
        notifications.refreshSilentNotification();
    }

    void handleUploadProgress(long received, long total) {
        incomingReceived = received;
        incomingTotal = total;
        notifications.refreshSilentNotification();
    }

    void handleUploadEnd(boolean stored, String path) {
        incomingActive = false;
        incomingReceived = 0;
        incomingTotal = 0;
        boolean share = incomingAppShare;
        incomingAppShare = false;
        if (share && stored && path != null) {
            notifications.noteReceivedFile(path);
        }
        notifications.refreshSilentNotification();
    }

    public void cancel(TransferServers servers) {
        notifications.cancelReceivedBanner();
        servers.cancelIncoming();
        notifications.refreshSilentNotification();
    }
}
