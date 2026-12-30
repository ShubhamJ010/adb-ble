package in.sj010.adbble.usage;

import java.util.Objects;

final class DeviceTelemetryMonitorStateDiff {
    private final DeviceTelemetryMonitorState state;
    private final DeviceTelemetryMonitorAccess access;
    private final DeviceTelemetryMonitorSnapshots snapshots;

    DeviceTelemetryMonitorStateDiff(DeviceTelemetryMonitorState state,
                                    DeviceTelemetryMonitorAccess access,
                                    DeviceTelemetryMonitorSnapshots snapshots) {
        this.state = state;
        this.access = access;
        this.snapshots = snapshots;
    }

    boolean sameDeviceState() {
        return state.batteryPct == state.lastEmittedBattery
                && state.isCharging == state.lastEmittedCharging
                && state.ringerMode == state.lastEmittedRinger
                && state.dndFilter == state.lastEmittedDndFilter
                && state.notificationCount == state.lastEmittedNotifCount
                && Objects.equals(state.deviceName, state.lastEmittedName)
                && state.screenOn == state.lastEmittedScreen
                && state.deviceLocked == state.lastEmittedLocked;
    }
    boolean sameTelemetryState() {
        return sameDeviceState() && snapshots.sameAppState() && snapshots.sameThemeState();
    }
    void emitIfChanged() {
        final byte[] payload;
        final DeviceTelemetryMonitor.Listener target;
        synchronized (state) {
            if (sameTelemetryState()) return;
            snapshots.snapshotLastEmittedLocked();
            target = state.listener;
            payload = target != null ? snapshots.toCborBytes() : null;
        }
        if (target != null && payload != null) {
            target.onTelemetryChanged(payload);
        }
    }
    void refreshNotificationCount() {
        access.refreshNotificationCountValue();
        emitIfChanged();
    }
    final Runnable notifDebounceRunnable = this::refreshNotificationCount;
}
