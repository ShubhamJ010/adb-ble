package in.sj010.adbble.usage;

import android.content.Context;

import java.util.concurrent.Executor;

/**
 * Observes local Android telemetry (battery, charging state, ringer mode,
 * active notification count, device name) using native Android APIs without ADB.
 */
public final class DeviceTelemetryMonitor {
    public interface Listener {
        void onTelemetryChanged(byte[] cborPayload);
    }

    private final DeviceTelemetryMonitorState state;
    private final DeviceTelemetryMonitorAccess access;
    private final DeviceTelemetryMonitorSnapshots snapshots;
    private final DeviceTelemetryMonitorStateDiff diff;
    private final DeviceTelemetryMonitorScreenState screenState;
    private final DeviceTelemetryMonitorForeground foreground;
    private final DeviceTelemetryMonitorRefresh refresh;

    public DeviceTelemetryMonitor(Context context) {
        this.state = new DeviceTelemetryMonitorState(context.getApplicationContext());
        this.access = new DeviceTelemetryMonitorAccess(this.state);
        this.snapshots = new DeviceTelemetryMonitorSnapshots(this.state, this.access);
        this.diff = new DeviceTelemetryMonitorStateDiff(this.state, this.access, this.snapshots);
        this.screenState = new DeviceTelemetryMonitorScreenState(this.state, this.diff);
        this.foreground = new DeviceTelemetryMonitorForeground(
                this.state, this.access, this.snapshots, this.diff, this.screenState);
        this.refresh = new DeviceTelemetryMonitorRefresh(
                this.state, this.access, this.snapshots, this.diff, this.screenState, this.foreground);
    }

    public void setListener(Listener listener) { access.setListener(listener); }
    public void setHeavyExecutor(Executor executor) { access.setHeavyExecutor(executor); }
    public byte[] toCborBytes() { return snapshots.toCborBytes(); }
    public void refreshForegroundApp() { foreground.refreshForegroundApp(); }
    public void notifyNotificationsChanged() { foreground.notifyNotificationsChanged(); }
    public void start() { refresh.start(); }
    public void stop() { refresh.stop(); }

    /**
     * Re-reads version and access flags, then emits if anything changed.
     * A grant made while the link is up does not restart the service, so the
     * caller has to ask for a refresh. Call off the GATT thread: PackageManager,
     * AppOps and Shizuku checks can block.
     */
    public void refreshAccess() {
        synchronized (state) {
            snapshots.refreshAppInfo();
            foreground.refreshForegroundAppLocked(false);
        }
        diff.emitIfChanged();
    }
    /** Explicit Mac refresh (0x03): recompute top-used apps even inside the TTL. */
    public void forceRefreshForegroundApp() {
        synchronized (state) {
            foreground.refreshForegroundAppLocked(true);
        }
        diff.emitIfChanged();
    }
    /// Sends the current snapshot to the listener even when unchanged, so a
    /// newly subscribed Mac gets battery and app telemetry immediately.
    /// Syncs the last-emitted snapshot so the next emitIfChanged does not
    /// resend the same payload.
    public void emitForSubscriber() {
        final byte[] payload;
        final Listener target;
        synchronized (state) {
            target = state.listener;
            payload = target != null ? snapshots.toCborBytes() : null;
            if (target != null && payload != null) {
                snapshots.snapshotLastEmittedLocked();
            }
        }
        if (target != null && payload != null) {
            target.onTelemetryChanged(payload);
        }
    }
}
