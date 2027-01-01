import XCTest
@testable import AdbBle

final class DeviceSwitchTests: XCTestCase {
    private let onePlus = SetupDeviceRecord(
        identity: "OP8T-KB2001-8F2C",
        serial: "192.168.1.80:38003",
        name: "SJ's OnePlus 8T",
        model: "OnePlus 8T",
        pairedAt: Date()
    )
    private let pixel = SetupDeviceRecord(
        identity: "P9P-GZC4K-2A91",
        serial: "192.168.1.84:42117",
        name: "Pixel 9 Pro",
        model: "Pixel 9 Pro",
        pairedAt: Date()
    )
    private let galaxy = SetupDeviceRecord(
        identity: "S24-R5CX-7D40",
        serial: "192.168.1.91:39827",
        name: "Galaxy S24",
        model: "SM-S921B",
        pairedAt: Date()
    )

    private func makeModel() -> AppModel {
        let suite = "DeviceSwitchTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("adb-endpoint-\(UUID().uuidString).json")
        return AppModel(defaults: defaults, startsControlServer: false, adbEndpointCacheURL: cacheURL)
    }

    func testIsCurrentPhoneRequiresConnectedLinkAndMatch() {
        let model = makeModel()
        model.device.deviceName = "SJ's OnePlus 8T"
        model.link.isGattConnected = false
        XCTAssertFalse(model.deviceSwitch.isCurrentPhone(onePlus))

        model.link.isGattConnected = true
        XCTAssertTrue(model.deviceSwitch.isCurrentPhone(onePlus))
        XCTAssertFalse(model.deviceSwitch.isCurrentPhone(pixel))

        model.device.deviceName = nil
        model.settings.endpoint = Endpoint(ip: "192.168.1.91", port: 0)
        XCTAssertTrue(model.deviceSwitch.isCurrentPhone(galaxy))
        XCTAssertFalse(model.deviceSwitch.isCurrentPhone(onePlus))
    }

    func testSwitchTargetMatchesNameModelOrDiscoveredIP() {
        let model = makeModel()
        let unknown = Endpoint(ip: "0.0.0.0", port: 0)
        XCTAssertTrue(model.deviceSwitch.switchTargetMatches(pixel, endpoint: unknown, advertisedName: "pixel 9 pro"))
        XCTAssertTrue(model.deviceSwitch.switchTargetMatches(galaxy, endpoint: unknown, advertisedName: "SM-S921B"))
        XCTAssertFalse(model.deviceSwitch.switchTargetMatches(pixel, endpoint: unknown, advertisedName: "OnePlus 8T"))

        let pixelEndpoint = Endpoint(ip: "192.168.1.84", port: 0)
        XCTAssertTrue(model.deviceSwitch.switchTargetMatches(pixel, endpoint: pixelEndpoint, advertisedName: nil))
        XCTAssertFalse(model.deviceSwitch.switchTargetMatches(galaxy, endpoint: pixelEndpoint, advertisedName: nil))
    }

    func testSwitchToDeviceWhenBluetoothOffSetsNotice() {
        let model = makeModel()
        model.link.bluetoothState = .poweredOff
        model.deviceSwitch.switchToDevice(pixel)

        XCTAssertEqual(model.deviceSwitch.notice, "Bluetooth is off")
        XCTAssertNil(model.deviceSwitch.switchingIdentity)
    }

    func testFinishDeviceSwitchClearsTargetAndFilter() {
        let model = makeModel()
        model.deviceSwitch.switchingIdentity = pixel.identity
        model.ble.advertisementFilter = { _, _ in false }

        model.deviceSwitch.finish(matched: true)

        XCTAssertNil(model.deviceSwitch.switchingIdentity)
        XCTAssertNil(model.ble.advertisementFilter)
    }

    @MainActor
    func testAdbTargetsOnlyBlePairedDeviceAmongThreeAttached() async {
        let suite = "DeviceSwitchTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("adb-endpoint-\(UUID().uuidString).json")

        let adb = MockAdbRunner()
        adb.serverRunning = true
        adb.devicesToList = [
            AdbDevice(serial: "192.168.1.80:38003", model: "OnePlus 8T", state: "device"),
            AdbDevice(serial: "192.168.1.84:42117", model: "GEC77", state: "device"),
            AdbDevice(serial: "192.168.1.99:5555", model: "Random", state: "device"),
        ]
        adb.readySerials = Set(adb.devicesToList.map(\.serial))
        adb.hardwareIds = [
            "192.168.1.80:38003": onePlus.identity,
            "192.168.1.84:42117": pixel.identity,
            "192.168.1.99:5555": "RANDOM-0001",
        ]

        let model = AppModel(adb: adb, defaults: defaults, startsControlServer: false, adbEndpointCacheURL: cacheURL)
        model.settings.autoConnect = false
        model.setup.seedSnapshotDevices([onePlus, pixel])
        model.link.isGattConnected = true
        model.device.deviceName = "SJ's OnePlus 8T"
        model.settings.endpoint = Endpoint(ip: "192.168.1.84", port: 0) // wrong paired phone's IP

        let adoptedOther = await model.device.syncExternalAdbConnection(startDaemonIfNeeded: false)
        XCTAssertFalse(adoptedOther)
        XCTAssertFalse(model.device.isAdbConnected)

        model.settings.endpoint = Endpoint(ip: "192.168.1.80", port: 0)
        let adoptedBle = await model.device.syncExternalAdbConnection(startDaemonIfNeeded: false)
        XCTAssertTrue(adoptedBle)
        XCTAssertTrue(model.device.isAdbConnected)
        XCTAssertEqual(model.settings.endpoint, Endpoint(ip: "192.168.1.80", port: 38003))
        XCTAssertEqual(model.deviceSwitch.activeBlePairedDevice?.identity, onePlus.identity)

        model.device.adbDisconnect()
        let deadline = Date().addingTimeInterval(2.0)
        while model.device.isAdbConnected && Date() < deadline {
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertFalse(model.device.isAdbConnected)
        XCTAssertEqual(adb.killServerCount, 0)
        XCTAssertEqual(adb.disconnectedEndpoints, [Endpoint(ip: "192.168.1.80", port: 38003)])
    }
}
