import XCTest
@testable import AdbBle

final class IconCacheTests: XCTestCase {
    private final class FetchCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        var value: Int {
            lock.lock()
            defer { lock.unlock() }
            return count
        }

        func increment() {
            lock.lock()
            count += 1
            lock.unlock()
        }
    }

    /// Concurrent misses for the same asset must coalesce into one phone fetch;
    /// every caller still gets the resulting file URL.
    func testConcurrentFetchesCoalesce() async {
        let counter = FetchCounter()
        // Random key so a real cached image can never short-circuit the fetch.
        let key = "test-\(UUID().uuidString)"
        let fetcher: (String) async -> Data? = { _ in
            counter.increment()
            try? await Task.sleep(for: .milliseconds(300))
            return Data(repeating: 0x89, count: 32)
        }
        defer {
            if let url = IconCache.shared.cachedNotifImageURL(for: key) {
                try? FileManager.default.removeItem(at: url)
            }
        }

        async let first = IconCache.shared.ensureNotifImage(
            key: key, endpoint: nil, httpPort: 0, l2capFetcher: fetcher
        )
        async let second = IconCache.shared.ensureNotifImage(
            key: key, endpoint: nil, httpPort: 0, l2capFetcher: fetcher
        )
        let results = await (first, second)

        XCTAssertEqual(counter.value, 1)
        XCTAssertNotNil(results.0)
        XCTAssertEqual(results.0, results.1)
    }
}
