package in.sj010.adbble.service;

import java.util.Objects;

abstract class DeviceTelemetryMonitorStateDiff extends DeviceTelemetryMonitorSnapshots {
    boolean sameDeviceState() {
        return batteryPct == lastEmittedBattery
                && isCharging == lastEmittedCharging
                && ringerMode == lastEmittedRinger
                && dndFilter == lastEmittedDndFilter
                && notificationCount == lastEmittedNotifCount
                && Objects.equals(deviceName, lastEmittedName)
                && screenOn == lastEmittedScreen
                && deviceLocked == lastEmittedLocked;
    }
    boolean sameTelemetryState() {
        return sameDeviceState() && sameAppState() && sameThemeState();
    }
    void emitIfChanged() {
        final byte[] payload;
        final Listener target;
        synchronized (this) {
            if (sameTelemetryState()) return;
            snapshotLastEmittedLocked();
            target = listener;
            payload = target != null ? toCborBytes() : null;
        }
        if (target != null && payload != null) {
            target.onTelemetryChanged(payload);
        }
    }
    void refreshNotificationCount() {
        refreshNotificationCountValue();
        emitIfChanged();
    }
    final Runnable notifDebounceRunnable = this::refreshNotificationCount;
}
