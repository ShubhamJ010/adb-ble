import XCTest
@testable import AdbBle

final class MediaLinkTimestampTests: XCTestCase {
    func testBundleIDClassification() {
        XCTAssertTrue(LocalMediaWatcher.isBrowserBundleID("com.ardia.browser"))
        XCTAssertTrue(LocalMediaWatcher.isBrowserBundleID("com.apple.Safari"))
        XCTAssertTrue(LocalMediaWatcher.isBrowserBundleID("org.mozilla.firefox"))
        XCTAssertTrue(LocalMediaWatcher.isBrowserBundleID("app.zen-browser.zen"))
        XCTAssertFalse(LocalMediaWatcher.isBrowserBundleID("com.colliderli.iina"))
        XCTAssertFalse(LocalMediaWatcher.isBrowserBundleID(""))

        XCTAssertTrue(LocalMediaWatcher.isLocalPlayerBundleID("com.colliderli.iina"))
        XCTAssertTrue(LocalMediaWatcher.isLocalPlayerBundleID("org.videolan.vlc"))
        XCTAssertFalse(LocalMediaWatcher.isLocalPlayerBundleID("com.ardia.browser"))
        XCTAssertFalse(LocalMediaWatcher.isLocalPlayerBundleID(""))
    }

    func testURLsMatchIgnoringTime() {
        let a = URL(string: "https://www.youtube.com/watch?v=abc123&t=45s")!
        let b = URL(string: "https://youtube.com/watch?v=abc123")!
        let c = URL(string: "https://twitter.com/user/status/1")!
        let d = URL(string: "https://cinejoy.pk/watch/tv/1622/4/15")!

        XCTAssertTrue(LocalMediaWatcher.urlsMatchIgnoringTime(a, b))
        XCTAssertFalse(LocalMediaWatcher.urlsMatchIgnoringTime(b, c))
        XCTAssertFalse(LocalMediaWatcher.urlsMatchIgnoringTime(d, c))
        XCTAssertTrue(LocalMediaWatcher.urlsMatchIgnoringTime(d, d))
    }

    func testTimestampableAndStampedURL() {
        let yt = URL(string: "https://www.youtube.com/watch?v=abc123&t=10s")!
        let short = URL(string: "https://www.youtube.com/shorts/abc123")!
        let cinejoy = URL(string: "https://cinejoy.pk/watch/tv/1622/4/15")!

        XCTAssertTrue(StreamStore.isTimestampableWebURL(yt))
        XCTAssertFalse(StreamStore.isTimestampableWebURL(short))
        XCTAssertFalse(StreamStore.isTimestampableWebURL(cinejoy))

        let stamped = StreamStore.timestampedURL(yt, posSec: 740)
        let comps = URLComponents(url: stamped, resolvingAgainstBaseURL: false)
        let tItems = comps?.queryItems?.filter { $0.name == "t" } ?? []
        XCTAssertEqual(tItems.count, 1)
        XCTAssertEqual(tItems.first?.value, "740s")
    }
}
