package in.sj010.adbble.service;

abstract class AdbBleServiceNotificationDispatch extends AdbBleServiceNotifConfig {
    final Runnable postReceived = this::flushReceivedNotification;
}
