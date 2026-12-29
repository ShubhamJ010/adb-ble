package in.sj010.adbble.service;

import android.content.Context;
import android.content.pm.PackageManager;
import android.media.AudioManager;

import rikka.shizuku.Shizuku;

/**
 * Observes local Android telemetry (battery, charging state, ringer mode,
 * active notification count, device name) using native Android APIs without ADB.
 */
public final class DeviceTelemetryMonitor extends DeviceTelemetryMonitorRefresh {
    /**
     * Re-reads version and access flags, then emits if anything changed.
     * A grant made while the link is up does not restart the service, so the
     * caller has to ask for a refresh. Call off the GATT thread: PackageManager,
     * AppOps and Shizuku checks can block.
     */
    public void refreshAccess() {
        synchronized (this) {
            refreshAppInfo();
            refreshForegroundAppLocked(false);
        }
        emitIfChanged();
    }
    /** Explicit Mac refresh (0x03): recompute top-used apps even inside the TTL. */
    public void forceRefreshForegroundApp() {
        synchronized (this) {
            refreshForegroundAppLocked(true);
        }
        emitIfChanged();
    }
    /// Sends the current snapshot to the listener even when unchanged, so a
    /// newly subscribed Mac gets battery and app telemetry immediately.
    /// Syncs the last-emitted snapshot so the next emitIfChanged does not
    /// resend the same payload.
    public void emitForSubscriber() {
        final byte[] payload;
        final Listener target;
        synchronized (this) {
            target = listener;
            payload = target != null ? toCborBytes() : null;
            if (target != null && payload != null) {
                snapshotLastEmittedLocked();
            }
        }
        if (target != null && payload != null) {
            target.onTelemetryChanged(payload);
        }
    }
    public DeviceTelemetryMonitor(Context context) {
        this.context = context.getApplicationContext();
        this.audioManager = (AudioManager) this.context.getSystemService(Context.AUDIO_SERVICE);
    }
}
