import CoreBluetooth
import Foundation
import Observation

@Observable
final class LinkStore {
    struct Dependencies {
        let ble: BleLink
        let settings: AppModelSettingsStore
        let appendLog: (String) -> Void
        let setSmartAutoSync: (Bool) -> Void
        let setErrorText: (String?) -> Void
    }

    static let sleepProbeInterval: TimeInterval = 60
    let backoffDelays: [TimeInterval] = [1, 2, 5, 10, 30, 60]

    var isProbing = false
    var probeStarted: Date?
    var bluetoothState: CBManagerState = .unknown
    var isGattConnected = false
    var smartLinkPhase: SmartLinkPhase = .off
    var nextReconnectAt: Date?
    @ObservationIgnored var backoffStep = 0
    @ObservationIgnored var reconnectWork: DispatchWorkItem?
    @ObservationIgnored var linkGeneration = 0
    @ObservationIgnored var pendingReconnectRetry: (() -> Void)?
    @ObservationIgnored var reconnectRetryBudget = 0
    @ObservationIgnored var activityToken: NSObjectProtocol?

    @ObservationIgnored private let dependencies: Dependencies

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    var ble: BleLink { dependencies.ble }
    var settings: AppModelSettingsStore { dependencies.settings }
    var appendLog: (String) -> Void { dependencies.appendLog }
    var setErrorText: (String?) -> Void { dependencies.setErrorText }

    var autoGattConnect: Bool { settings.autoGattConnect }
    var timeout: TimeInterval { settings.timeout }
    var isClipboardNotifyEnabled: Bool { settings.isClipboardNotifyEnabled }
    var isLinkNotifyEnabled: Bool { settings.isLinkNotifyEnabled }
    var isNotifForwardEnabled: Bool { settings.isNotifForwardEnabled }

    var isSmartAutoSync: Bool {
        get { settings.isSmartAutoSync }
        set { dependencies.setSmartAutoSync(newValue) }
    }

    var wantsLiveLink: Bool {
        isSmartAutoSync || isClipboardNotifyEnabled || isLinkNotifyEnabled || isNotifForwardEnabled || autoGattConnect
    }

    /// Explicitly connect GATT link to Android.
    func connectGatt() {
        ble.ensureAdaptiveLink(timeout: 4) { [weak self] ok in
            self?.appendLog("auto gatt: \(ok ? "connected" : "failed")")
        }
    }

    func handleTimeout() {
        stopProbing()
        setErrorText("Android did not answer in \(Int(timeout))s")
        appendLog("timeout · no reply")
    }

    func stopProbing() {
        isProbing = false
        probeStarted = nil
    }
}
