import Foundation

extension AppModel {
    func syncPhoneNotifSettings() {
        ble.writeNotifCommand(opcode: 0x06, body: [
            "forwarding": isNotifForwardEnabled,
            "screenGate": isScreenGateEnabled,
            "dndSync": isDndSyncEnabled,
            "maxApps": isTopAppsNotifEnabled ? topAppLimit : 0,
            "clipRetentionHours": clipRetentionHours,
            "autoCopySharedImage": isAutoCopySharedImageEnabled,
            "bleHighTxPower": isBleHighTxPowerEnabled,
        ])
    }

    /// Clip retention and BLE range share the config channel; keep them in
    /// step even when notification forwarding is off.
    func syncConfigWhenForwardingDisabled() {
        ble.writeNotifCommand(opcode: 0x06, body: [
            "forwarding": false,
            "clipRetentionHours": clipRetentionHours,
            "autoCopySharedImage": isAutoCopySharedImageEnabled,
            "bleHighTxPower": isBleHighTxPowerEnabled,
        ])
    }
}
