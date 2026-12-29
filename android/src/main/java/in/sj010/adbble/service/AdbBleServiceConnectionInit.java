package in.sj010.adbble.service;

import in.sj010.adbble.ble.BleClipboardServer;
import in.sj010.adbble.clipboard.ClipItem;
import in.sj010.adbble.clipboard.ClipboardHistory;
import in.sj010.adbble.notify.HandoverNotifications;
import in.sj010.adbble.transfer.ClipImageServer;
import in.sj010.adbble.transfer.FsServer;
import in.sj010.adbble.transfer.L2capAssetServer;
import in.sj010.adbble.usage.UsageTracker;

import android.bluetooth.BluetoothDevice;
import android.util.Log;

abstract class AdbBleServiceConnectionInit extends AdbBleServiceForwardingInit {
    void installConnectionListener() {
        bleClipboardServer.setConnectionStateListener(new BleClipboardServer.OnConnectionStateListener() {
            @Override
            public void onConnected(BluetoothDevice device) {
                handleMacConnected(device);
            }

            @Override
            public void onDisconnected(BluetoothDevice device) {
                handleMacDisconnected();
            }
        });
    }
    void handleClipReceived(String text) {
        if (text == null || text.trim().isEmpty()) return;
        pendingOfflineClip = null;
        pendingOfflineClipItem = null;
        offlineClipGuardUntilMs = 0L;
        stagedMacHandoverClip = text;
        stagedMacClipNotified = false;
        lastMacClipReceivedAt = System.currentTimeMillis();
        if (clipboardMonitor != null) {
            applyMacClipText(text);
        }
        Log.i(TAG, "Staged Mac handover clip (" + text.length() + " chars)");
        // A link shared while the Mac is live gets its rich notification right away.
        String trimmed = text.trim();
        if (HandoverNotifications.isLink(trimmed)) {
            stagedMacClipNotified = true;
            handoverExecutor.execute(() -> postHandoverNotification(trimmed));
        }
    }
    void handleScreenshotSyncToggle(boolean enabled) {
        if (clipboardMonitor != null) {
            clipboardMonitor.setAutoSyncScreenshots(enabled);
            syncImageServerState();
        }
    }
    void handleClipboardImageSyncToggle(boolean enabled) {
        if (clipboardMonitor != null) {
            clipboardMonitor.setSyncClipboardImages(enabled);
            syncImageServerState();
            if (enabled) {
                runOnIo(this::flushPendingOfflineImage);
            }
        }
    }
    void clearFreshClipRequest() {
        activePullId = 0L;
        pendingPullAnswer = null;
    }
    void installServerListeners() {
        bleClipboardServer.setAdbCommandListener(this::handleAdbCommandFromMac);
        bleClipboardServer.setAuthCheck(this::isMacAuthorized);
        bleClipboardServer.setResponseExecutor(ioExecutor);
        bleClipboardServer.setFreshClipRequestListener(this::requestFreshClip);
        bleClipboardServer.setFreshClipTimeoutListener(this::clearFreshClipRequest);
        bleClipboardServer.setClipSubscriptionListener(device -> flushPendingOfflineClip());
        bleClipboardServer.setImageSubscriptionListener(device -> runOnIo(() -> {
            sendImageServerReady(device);
            flushPendingOfflineImage();
        }));
        bleClipboardServer.setImagePushRequestedListener(device -> runOnIo(() -> sendImageServerReady(device)));
        bleClipboardServer.setScreenshotSyncToggleListener(this::handleScreenshotSyncToggle);
        bleClipboardServer.setClipboardImageSyncToggleListener(this::handleClipboardImageSyncToggle);
    }
    void restoreBootOfflineClip() {
        String bootOfflineClip = sPendingOfflineClip;
        int bootOfflineOrigin = sPendingOfflineClipOrigin;
        sPendingOfflineClip = null;
        sPendingOfflineClipOrigin = ClipItem.ORIGIN_TILE;
        if (bootOfflineClip != null && !bootOfflineClip.isEmpty()) {
            pendingOfflineClipItem = clipboardHistory.pushText(
                    bootOfflineClip, bootOfflineOrigin, null);
            pendingOfflineClip = bootOfflineClip;
            pendingOfflineClipOrigin = bootOfflineOrigin;
        }
    }
    void handleUploadProgress(long received, long total) {
        incomingReceived = received;
        incomingTotal = total;
        refreshSilentNotification();
    }
    void handleUploadEnd(boolean stored, String path) {
        incomingActive = false;
        incomingReceived = 0;
        incomingTotal = 0;
        boolean share = incomingAppShare;
        incomingAppShare = false;
        if (share && stored && path != null) {
            if (receivedBurstCount.get() == 0) receivedBurstName = path;
            receivedBurstCount.incrementAndGet();
            handler.removeCallbacks(postReceived);
            // A folder send is one PUT per file; wait for the quiet gap.
            handler.postDelayed(postReceived, 1200);
        }
        refreshSilentNotification();
    }
    void handleUploadStart(long total, boolean appShare) {
        // The next file of the same batch: keep the count, hold the banner.
        handler.removeCallbacks(postReceived);
        incomingTotal = total;
        incomingReceived = 0;
        incomingAppShare = appShare;
        // A tiny file lands before the card could even be read.
        incomingActive = total >= INCOMING_CARD_MIN_BYTES;
        refreshSilentNotification();
    }
    void installFsTransferListener() {
        fsServer.setTransferListener(new FsServer.TransferListener() {
            // Mac -> phone PUT bytes. The phone mirrors progress, may abort the
            // body, and reports the finished share; the Mac still owns Retry.
            @Override
            public void onUploadStart(String label, long total, boolean appShare) {
                handleUploadStart(total, appShare);
            }

            @Override
            public void onUploadProgress(long received, long total) {
                handleUploadProgress(received, total);
            }

            @Override
            public void onUploadEnd(boolean stored, String path) {
                handleUploadEnd(stored, path);
            }
        });
    }
    void initTransferServers() {
        usageTracker = new UsageTracker(this);
        assetStore.registerRoutes(transferRoutes);
        registerClipboardRoutes();
        clipImageServer = new ClipImageServer(this, transferRoutes);
        fsServer = new FsServer(this, transferRoutes, shareStore);
        fsServer.setListener(() -> {
            // Idle sleep closed the port: tell the Mac it must wake us again.
            if (bleClipboardServer != null) {
                bleClipboardServer.notifyFsResult(0, "0.0.0.0");
            }
        });
        l2capAssetServer = new L2capAssetServer(this, transferRoutes);
        bleClipboardServer.setL2capReadySupplier(() -> l2capAssetServer != null && l2capAssetServer.getPsm() > 0);
    }
    void initClipboardServer() {
        // Start BLE Clipboard GATT Server and Monitor
        android.content.SharedPreferences prefs = getSharedPreferences(SERVICE_PREFS, MODE_PRIVATE);
        loadPairToken(prefs);
        clipboardHistory = new ClipboardHistory(this);
        clipboardHistory.setRetentionHours(prefs.getInt(
                KEY_CLIP_RETENTION_HOURS, ClipboardHistory.DEFAULT_RETENTION_HOURS));
        restoreBootOfflineClip();
        bleClipboardServer = new BleClipboardServer(this, clipboardHistory);
        bleClipboardServer.setClipReceivedListener(this::handleClipReceived);
        installConnectionListener();
        installServerListeners();
        initTransferServers();
        installFsTransferListener();
        installTelemetryAndNotifListeners();
        bleClipboardServer.start();
    }
}
