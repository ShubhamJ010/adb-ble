import XCTest
@testable import AdbBle

extension AdbSetupTests {
    @MainActor
    func testRefreshAdbVerifiesSetupIdentityForBluetoothIp() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        saveSetupIdentity("426bf558", serial: "192.168.1.80:42131", defaults: defaults)
        let adb = MockAdbRunner()
        adb.serverRunning = true
        adb.readySerials = ["192.168.1.99:5555", "192.168.1.80:42131"]
        adb.hardwareIds["192.168.1.80:42131"] = "426bf558"
        adb.devicesToList = [
            AdbDevice(serial: "192.168.1.99:5555", model: "Other", state: "device"),
            AdbDevice(serial: "192.168.1.80:42131", model: "KB2001", state: "device"),
        ]
        let model = AppModel(adb: adb, defaults: defaults, startsControlServer: false, adbEndpointCacheURL: tempCacheURL())
        model.settings.autoConnect = false
        model.link.isGattConnected = true
        model.device.handleAdbState(.shizukuNoPermission, wifiIp: "192.168.1.80")
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertTrue(model.device.isAdbConnected)
        XCTAssertEqual(model.settings.endpoint, Endpoint(ip: "192.168.1.80", port: 42131))
        XCTAssertEqual(model.device.adbNextAction, .disconnect)

        let mismatchModel = AppModel(adb: adb, defaults: defaults, startsControlServer: false, adbEndpointCacheURL: tempCacheURL())
        mismatchModel.settings.autoConnect = false
        mismatchModel.link.isGattConnected = true
        mismatchModel.settings.endpoint = Endpoint(ip: "192.168.1.80", port: 0)
        adb.hardwareIds["192.168.1.80:42131"] = "different-phone"
        let rejected = await mismatchModel.device.syncExternalAdbConnection(startDaemonIfNeeded: false)
        XCTAssertFalse(rejected)
        XCTAssertFalse(mismatchModel.device.isAdbConnected)
        adb.hardwareIds["192.168.1.80:42131"] = "426bf558"

        // Tracked endpoints without this phone's IP must drop isAdbConnected
        // instead of adopting a different device's IP.
        model.device.handleTrackedAdbDevices([Endpoint(ip: "192.168.1.99", port: 5555)])
        XCTAssertFalse(model.device.isAdbConnected)
        XCTAssertEqual(model.settings.endpoint, Endpoint(ip: "192.168.1.80", port: 0))

        // Refresh adopts matching device even when Shizuku is unpermitted.
        model.device.refreshAdb()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(model.device.isAdbConnected)
        XCTAssertFalse(model.device.isAdbRefreshing)
        XCTAssertEqual(model.settings.endpoint, Endpoint(ip: "192.168.1.80", port: 42131))

        // Different IP on Mac must never be adopted.
        let model2 = AppModel(adb: adb, defaults: defaults, startsControlServer: false, adbEndpointCacheURL: tempCacheURL())
        model2.settings.autoConnect = false
        model2.link.isGattConnected = true
        adb.devicesToList = [
            AdbDevice(serial: "192.168.1.99:5555", model: "Other", state: "device"),
            AdbDevice(serial: "USB123", model: "Phone", state: "device"),
        ]
        model2.device.handleAdbState(.shizukuNoPermission, wifiIp: "192.168.1.80")
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(model2.device.isAdbConnected)
        XCTAssertEqual(adb.killServerCount, 0)

        let noPermPayload: [UInt8] = [0x05, 0x00, 0x00, 192, 168, 1, 80]
        XCTAssertEqual(AdbState(controlPayload: Data(noPermPayload)), .shizukuNoPermission)
        XCTAssertEqual(AdbState.wifiIp(controlPayload: Data(noPermPayload)), "192.168.1.80")
    }

    func tempCacheURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("adb-endpoint-\(UUID().uuidString).json")
    }

    func testAdbEndpointCacheRoundTrip() {
        let url = tempCacheURL()
        defer { try? FileManager.default.removeItem(at: url) }

        XCTAssertNil(AdbEndpointCache.load(from: url))
        let endpoint = Endpoint(ip: "192.168.1.80", port: 41929)
        AdbEndpointCache.save(endpoint, to: url)
        XCTAssertEqual(AdbEndpointCache.load(from: url), endpoint)
        // A portless discovery must never overwrite the cached endpoint.
        AdbEndpointCache.save(Endpoint(ip: "192.168.1.80", port: 0), to: url)
        XCTAssertEqual(AdbEndpointCache.load(from: url), endpoint)
    }

    @MainActor
    func testCachedAdbEndpointConnectsWithoutFetch() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = tempCacheURL()
        defer { try? FileManager.default.removeItem(at: url) }
        AdbEndpointCache.save(Endpoint(ip: "192.168.1.80", port: 41929), to: url)

        let adb = MockAdbRunner()
        adb.readySerials = ["192.168.1.80:41929"]
        let model = AppModel(adb: adb, defaults: defaults, startsControlServer: false, adbEndpointCacheURL: url)
        model.settings.autoConnect = false
        model.link.isGattConnected = true
        model.settings.endpoint = Endpoint(ip: "192.168.1.80", port: 0)

        XCTAssertEqual(model.device.adbNextAction, .connect)
        model.device.adbConnect()
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertTrue(model.device.isAdbConnected)
        XCTAssertEqual(adb.connectedAddresses, ["192.168.1.80:41929"])
    }

    @MainActor
    func testCachedAdbEndpointFailureFetchesFreshPort() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = tempCacheURL()
        defer { try? FileManager.default.removeItem(at: url) }
        AdbEndpointCache.save(Endpoint(ip: "192.168.1.80", port: 41929), to: url)

        let adb = MockAdbRunner()
        adb.connectError = AdbRunner.AdbError.failed("connection refused")
        let model = AppModel(adb: adb, defaults: defaults, startsControlServer: false, adbEndpointCacheURL: url)
        model.settings.autoConnect = false
        model.link.isGattConnected = true
        model.settings.endpoint = Endpoint(ip: "192.168.1.80", port: 0)

        model.device.adbConnect()
        try? await Task.sleep(nanoseconds: 100_000_000)

        // Cached value was tried first, then the flow fell back to fetching
        // and connecting in the same step (connectAfter: true). Check logs
        // rather than `isAdbConnecting`, which settles back to false on CI
        // runners that lack Bluetooth hardware.
        XCTAssertEqual(adb.connectedAddresses, ["192.168.1.80:41929"])
        XCTAssertTrue(model.device.logs.contains { $0.text.contains("fetching IP & port from phone") })
        XCTAssertTrue(model.device.logs.contains { $0.text.contains("requesting ADB from Android") })
        XCTAssertFalse(model.device.isAdbFetching)
        XCTAssertEqual(model.settings.endpoint?.port, 0)
    }

    @MainActor
    func testCachedAdbEndpointIgnoredWhenPhoneIpDiffers() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = tempCacheURL()
        defer { try? FileManager.default.removeItem(at: url) }
        AdbEndpointCache.save(Endpoint(ip: "192.168.1.80", port: 41929), to: url)

        let model = AppModel(defaults: defaults, startsControlServer: false, adbEndpointCacheURL: url)
        model.settings.endpoint = Endpoint(ip: "10.0.0.5", port: 0)

        XCTAssertNil(model.device.usableCachedAdbEndpoint)
        XCTAssertNotEqual(model.device.adbNextAction, .connect)
    }

    @MainActor
    func testWebLinkOfferIsNotLocalStoppableStream() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = tempCacheURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let model = AppModel(adb: MockAdbRunner(), defaults: defaults, startsControlServer: false, adbEndpointCacheURL: url)
        model.link.isGattConnected = true

        let offered = model.stream.startWebLink(
            url: URL(string: "https://www.youtube.com/watch?v=abc")!,
            title: "Video",
            posSec: 0,
            auto: false
        )
        XCTAssertTrue(offered)
        XCTAssertNotNil(model.stream.activeStreamName)
        XCTAssertFalse(model.stream.activeStreamIsLocal)
        XCTAssertFalse(model.stream.isLocalStreamActive)

        model.stream.activeStreamIsLocal = true
        XCTAssertTrue(model.stream.isLocalStreamActive)

        // Explicit posSec must win over mirror position.
        model.media.lastMediaInfo = MediaRemoteSource.Info(
            title: "Video", artist: "", playing: true, posSec: 45, durSec: 200)
        XCTAssertTrue(model.stream.startWebLink(
            url: URL(string: "https://www.youtube.com/watch?v=abc")!,
            title: "Video", posSec: 120, auto: false))
        XCTAssertTrue(model.device.logs.last?.text.contains("pos=120") ?? false)

        // Call titles are excluded from stream offers.
        XCTAssertTrue(LocalMediaWatcher.isCallTitle("Zoom Meeting"))
        XCTAssertFalse(LocalMediaWatcher.isCallTitle("The Gulf Wars"))

        model.stream.stopStream(sendCancel: false)
        XCTAssertFalse(model.stream.isLocalStreamActive)
        XCTAssertNil(model.stream.activeStreamName)
    }

    @MainActor
    func testAutoOfferCancelIsTitleGated() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(adb: MockAdbRunner(), defaults: defaults, startsControlServer: false)
        model.link.isGattConnected = true
        XCTAssertTrue(model.stream.startWebLink(
            url: URL(string: "https://www.youtube.com/watch?v=abc")!,
            title: "The Gulf Wars [No AI]", posSec: 30, auto: true))
        // Other-source resume must not kill this offer.
        model.stream.cancelAutoStreamOffer(matching: MediaRemoteSource.Info(
            title: "Some Other Video", artist: "Other", playing: true, posSec: 0, durSec: 0))
        XCTAssertNotNil(model.stream.activeStreamName)
        // The offered media itself resuming withdraws it.
        model.stream.cancelAutoStreamOffer(matching: MediaRemoteSource.Info(
            title: "The Gulf Wars [No AI] - YouTube", artist: "Historically", playing: true, posSec: 0, durSec: 0))
        XCTAssertNil(model.stream.activeStreamName)
        // MR split title/artist (Cinejoy shape): episode title alone misses
        // the tab name, artist rescues the cancel.
        XCTAssertTrue(model.stream.startWebLink(
            url: URL(string: "https://cinejoy.pk/watch/tv/1/1/1")!,
            title: "Supernatural S1:E2 - Cinejoy", posSec: 80, auto: true))
        model.stream.cancelAutoStreamOffer(matching: MediaRemoteSource.Info(
            title: "S1 E2 – Wendigo", artist: "Supernatural", playing: true, posSec: 81, durSec: 2595))
        XCTAssertNil(model.stream.activeStreamName)
    }

    @MainActor
    func testWebOfferCooldownWindow() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(adb: MockAdbRunner(), defaults: defaults, startsControlServer: false)
        model.link.isGattConnected = true
        let url = URL(string: "https://www.youtube.com/watch?v=abc")!
        XCTAssertTrue(model.stream.startWebLink(url: url, title: "Video", posSec: 0, auto: true))
        model.stream.stopStream(sendCancel: false)
        // Immediate re-offer of same URL within cooldown is suppressed...
        XCTAssertFalse(model.stream.startWebLink(url: url, title: "Video", posSec: 0, auto: true))
        // ...but after the window it offers again.
        model.stream.lastWebOfferAt = Date().addingTimeInterval(-16)
        XCTAssertTrue(model.stream.startWebLink(url: url, title: "Video", posSec: 0, auto: true))
    }

    func testMatchesPreferredCinejoyArtistRescue() {
        // MR splits episode into title, series into artist; tab carries series.
        XCTAssertTrue(LocalMediaWatcher.matchesPreferred(
            tabTitle: "The Wonderfully Weird World of Gumball S1:E1 - Cinejoy",
            title: "S1 E1 – The Burger", artist: "The Wonderfully Weird World of Gumball"))
        XCTAssertTrue(LocalMediaWatcher.matchesPreferred(
            tabTitle: "The Gulf Wars [No AI]",
            title: "The Gulf Wars [No AI] - YouTube", artist: "Historically"))
        XCTAssertFalse(LocalMediaWatcher.matchesPreferred(
            tabTitle: "Local News - Example", title: "S1 E1 – The Burger", artist: "The Wonderfully Weird World of Gumball"))
        XCTAssertFalse(LocalMediaWatcher.matchesPreferred(
            tabTitle: "Anything", title: nil, artist: nil))
    }

    func testStreamTitlesMatchAcrossSuffixes() {
        XCTAssertTrue(LocalMediaWatcher.titlesMatch(
            "Why the Internet is Dying. - YouTube",
            "Why the Internet is Dying."
        ))
        XCTAssertTrue(LocalMediaWatcher.titlesMatch("Movie.mkv", "Movie"))
        XCTAssertFalse(LocalMediaWatcher.titlesMatch("Other video - YouTube", "Why the Internet is Dying."))
        XCTAssertFalse(LocalMediaWatcher.titlesMatch("", "Why the Internet is Dying."))
        XCTAssertFalse(LocalMediaWatcher.titlesMatch("Up", "Up in Smoke"))
        XCTAssertTrue(LocalMediaWatcher.titlesMatch("Up", "Up"))
    }

    @MainActor
    func testMacMediaMirrorDefaultsOff() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = AppModel(defaults: defaults, startsControlServer: false)
        XCTAssertFalse(model.settings.isMacMediaMirrorEnabled)
    }

    @MainActor
    func testSettingsMenuItemUsesCommandComma() {
        let menu = AppDelegate.makeMainMenu()
        let items = menu.items.flatMap { [$0] + ($0.submenu?.items ?? []) }
        let settings = items.first { $0.title == "Settings…" }
        XCTAssertNotNil(settings)
        XCTAssertEqual(settings?.keyEquivalent, ",")
        XCTAssertTrue(settings?.keyEquivalentModifierMask.contains(.command) ?? false)
    }
}
