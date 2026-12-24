import XCTest
@testable import AdbBle

final class ClipSyncTests: XCTestCase {
    private func makeStore(
        inMemory: Bool = true,
        retentionHours: Int = ClipConstants.defaultRetentionHours
    ) -> (MacClipStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adble-clip-tests-\(UUID().uuidString)", isDirectory: true)
        let store = MacClipStore(directory: dir, inMemory: inMemory, retentionHours: retentionHours)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return (store, dir)
    }

    private func wireItem(
        seq: Int64,
        key: String,
        kind: Int = ClipKind.text,
        text: String? = nil,
        origin: Int = ClipOrigin.phoneCopy,
        lastCopied: Int64 = 1_000,
        firstCopied: Int64? = nil,
        copyCount: Int = 1,
        pinned: Bool = false,
        sensitive: Bool = false,
        byteSize: Int64 = 0
    ) -> ClipWireItem {
        var dict: [String: Any] = [
            "s": seq,
            "dk": key,
            "k": kind,
            "ct": ClipSubtype.plain,
            "o": origin,
            "f": firstCopied ?? lastCopied,
            "l": lastCopied,
            "c": copyCount,
            "b": byteSize,
            "w": 0,
            "h": 0,
            "se": sensitive,
            "pi": pinned,
        ]
        if let text { dict["tx"] = text }
        return ClipWireItem(dict: dict)
    }

    // MARK: - Wire format

    func testTextEnvelopeRoundTripAndInvalid() {
        let data = ClipTextEnvelope.encode(seq: 0x0102_0304_0506_0708, lastCopiedAtMs: 1_700_000_000_123, text: "héllo")
        XCTAssertEqual(data.count, 16 + "héllo".utf8.count)
        let parsed = ClipTextEnvelope.parse(data)
        XCTAssertEqual(parsed?.seq, 0x0102_0304_0506_0708)
        XCTAssertEqual(parsed?.lastCopiedAtMs, 1_700_000_000_123)
        XCTAssertEqual(parsed?.text, "héllo")
        XCTAssertNil(ClipTextEnvelope.parse(Data(repeating: 0, count: 15)))
        XCTAssertNil(ClipTextEnvelope.parse(Data("/.agents/skills/adbble".utf8)))
        let emptyText = ClipTextEnvelope.encode(seq: 1, lastCopiedAtMs: 0, text: "")
        XCTAssertEqual(ClipTextEnvelope.parse(emptyText)?.text, "")
    }

    func testHistoryPageDecodeAndReject() {
        let cbor = CborCodec.encode([
            "items": [[
                "s": 12,
                "dk": "t:abc",
                "k": ClipKind.link,
                "ct": ClipSubtype.url,
                "o": ClipOrigin.phoneCopy,
                "f": 900,
                "l": 1000,
                "c": 2,
                "tx": "https://example.com",
                "p": "https://example.com",
                "b": 19,
                "w": 0,
                "h": 0,
                "se": false,
                "pi": true,
            ]],
            "latestSeq": 20,
            "retentionHours": 48,
        ] as [String: Any])
        let page = ClipHistoryPage.parse(cbor)
        XCTAssertEqual(page?.latestSeq, 20)
        XCTAssertEqual(page?.retentionHours, 48)
        XCTAssertEqual(page?.items.count, 1)
        XCTAssertEqual(page?.items.first?.seq, 12)
        XCTAssertEqual(page?.items.first?.kind, ClipKind.link)
        XCTAssertEqual(page?.items.first?.contentSubtype, ClipSubtype.url)
        XCTAssertEqual(page?.items.first?.copyCount, 2)
        XCTAssertEqual(page?.items.first?.textBody, "https://example.com")
        XCTAssertEqual(page?.items.first?.isPinned, true)
        XCTAssertNil(ClipHistoryPage.parse(Data([0xFF, 0x00])))
    }

    func testClipPathsAndSHAValidation() {
        let sha = String(repeating: "a", count: 64)
        XCTAssertEqual(ClipImagePath.path(sha: sha), "/clip/image?sha=\(sha)")
        XCTAssertEqual(ClipImagePath.thumbPath(sha: sha), "/clip/image?sha=\(sha)&thumb=1")
        XCTAssertTrue(ClipImagePath.isValidSHA(sha))
        XCTAssertFalse(ClipImagePath.isValidSHA(String(repeating: "A", count: 64)))
        XCTAssertFalse(ClipImagePath.isValidSHA("short"))
        XCTAssertEqual(
            ClipImagePath.path(sinceSeq: 3, sinceTs: 4, limit: 100),
            "/clip/history?sinceSeq=3&sinceTs=4&limit=100"
        )
        XCTAssertEqual(
            ClipImagePath.path(sinceSeq: 3, sinceTs: 4, limit: 100, beforeTs: 5, beforeSeq: 2),
            "/clip/history?sinceSeq=3&sinceTs=4&limit=100&beforeTs=5&beforeSeq=2"
        )
    }

    func testMacClipStoreThumbnailCacheAndPrune() {
        let store = MacClipStore(inMemory: true)
        let now: Int64 = 1_700_000_000_000
        store.nowProvider = { now }
        let sha = String(repeating: "b", count: 64)
        let thumbData = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])

        XCTAssertNil(store.existingThumbnailURL(sha: sha))
        let item = store.upsertRemoteQuickImage(
            deviceID: "phone-1",
            seq: 1,
            lastCopiedAtMs: now,
            sha: sha,
            byteSize: 4096
        ).record
        XCTAssertNotNil(item)

        let cached = store.cacheThumbnail(thumbData, sha: sha)
        XCTAssertNotNil(cached)
        XCTAssertEqual(store.existingThumbnailURL(sha: sha), cached)

        // Survives prune while the clip row still exists (even with no full-res file).
        store.prune()
        XCTAssertEqual(store.existingThumbnailURL(sha: sha), cached)

        // Removed once orphan (row deleted by retention prune).
        store.nowProvider = { now + 8 * 24 * 3600_000 }
        store.prune()
        XCTAssertNil(store.existingThumbnailURL(sha: sha))

        // clearAll removes cached thumbnails too.
        _ = store.upsertRemoteQuickImage(
            deviceID: "phone-1",
            seq: 2,
            lastCopiedAtMs: store.nowProvider(),
            sha: sha,
            byteSize: 4096
        )
        XCTAssertNotNil(store.cacheThumbnail(thumbData, sha: sha))
        store.clearAll()
        XCTAssertNil(store.existingThumbnailURL(sha: sha))
    }

    func testBatchUpsertRemoteWireItems() {
        let store = MacClipStore(inMemory: true)
        let now: Int64 = 1_700_000_000_000
        store.nowProvider = { now }
        let items: [ClipWireItem] = (1...5).map { idx in
            ClipWireItem(dict: [
                "s": Int64(idx),
                "dk": "t:item-\(idx)",
                "k": 0,
                "f": now + Int64(idx),
                "l": now + Int64(idx),
                "tx": "item-\(idx)"
            ])
        }
        XCTAssertEqual(store.upsertRemoteWireItems(deviceID: "phone-1", items: items), 5)
        XCTAssertEqual(store.allRecords().count, 5)
    }

    func testClassifierSensitivityPreviewAndClamp() {
        XCTAssertEqual(ClipTextClassifier.subtype("https://example.com/a"), ClipSubtype.url)
        XCTAssertEqual(ClipTextClassifier.kind("https://example.com"), ClipKind.link)
        XCTAssertEqual(ClipTextClassifier.subtype("a@b.com"), ClipSubtype.email)
        XCTAssertEqual(ClipTextClassifier.subtype("123456"), ClipSubtype.otp)
        XCTAssertEqual(ClipTextClassifier.subtype("+1 555 0100"), ClipSubtype.phone)
        XCTAssertEqual(ClipTextClassifier.subtype("abc12345"), ClipSubtype.code)
        XCTAssertEqual(ClipTextClassifier.subtype("hello world"), ClipSubtype.plain)
        XCTAssertTrue(ClipTextClassifier.isSensitive("123456", subtype: ClipSubtype.otp))
        XCTAssertTrue(ClipTextClassifier.isSensitive("my password is x", subtype: ClipSubtype.plain))
        XCTAssertFalse(ClipTextClassifier.isSensitive("hello", subtype: ClipSubtype.plain))
        XCTAssertEqual(ClipTextClassifier.preview("a\nb"), "a b")
        let long = String(repeating: "x", count: 130)
        XCTAssertEqual(ClipTextClassifier.preview(long).count, 120)
        let clamped = ClipTextClassifier.clampUTF8(String(repeating: "é", count: 20), maxBytes: 20)
        XCTAssertLessThanOrEqual(clamped.utf8.count, 20)
        XCTAssertTrue(clamped.hasSuffix("…"))
    }

    // MARK: - Store retention / dedupe

    func testRetentionClamp() {
        XCTAssertEqual(MacClipStore.clampRetention(1), 24)
        XCTAssertEqual(MacClipStore.clampRetention(24), 24)
        XCTAssertEqual(MacClipStore.clampRetention(72), 72)
        XCTAssertEqual(MacClipStore.clampRetention(200), 168)
    }

    func testTTLPrunesUnpinnedButKeepsPinned() {
        let (store, _) = makeStore(retentionHours: 24)
        var now: Int64 = 1_000_000_000
        store.nowProvider = { now }
        let old = store.recordLocalText("old item")
        XCTAssertNotNil(old)
        let pinned = store.recordLocalText("pinned old")
        XCTAssertNotNil(pinned)
        store.setPinned(pinned!.id, pinned: true)
        now += Int64(25 * 3600 * 1000)
        let fresh = store.recordLocalText("fresh item")
        XCTAssertNotNil(fresh)
        let keys = Set(store.allRecords().map(\.dedupeKey))
        XCTAssertFalse(keys.contains(old!.dedupeKey))
        XCTAssertTrue(keys.contains(pinned!.dedupeKey))
        XCTAssertTrue(keys.contains(fresh!.dedupeKey))
    }

    func testRowCapKeepsNewestAndPinned() {
        let (store, _) = makeStore()
        var now: Int64 = 1_000_000_000
        store.nowProvider = { now }
        for index in 0..<205 {
            now += 2_000
            store.recordLocalText("item \(index)")
        }
        let records = store.allRecords()
        XCTAssertEqual(records.count, ClipConstants.maxRows)
        XCTAssertEqual(records.first?.textBody, "item 204")
        XCTAssertNil(records.first { $0.textBody == "item 0" })
    }

    func testLocalTextRecopyBumpsAndDebounces() {
        let (store, _) = makeStore()
        var now: Int64 = 1_000_000_000
        store.nowProvider = { now }
        let first = store.recordLocalText("same")
        XCTAssertEqual(first?.copyCount, 1)
        now += 500
        XCTAssertNil(store.recordLocalText("same"))
        XCTAssertEqual(store.allRecords().count, 1)
        now += 2_000
        let second = store.recordLocalText("same")
        XCTAssertEqual(second?.copyCount, 2)
        XCTAssertEqual(second?.firstCopiedAtMs, first?.firstCopiedAtMs)
        XCTAssertEqual(second?.lastCopiedAtMs, now)
        XCTAssertEqual(second?.dedupeKey, first?.dedupeKey)
        XCTAssertEqual(store.allRecords().count, 1)
    }

    func testLocalImageCacheAndDebounce() throws {
        let (store, _) = makeStore()
        var now: Int64 = 1_000_000_000
        store.nowProvider = { now }
        let data = Data([0x89, 0x50, 0x4E, 0x47])
        let sha = ClipTextClassifier.sha256Hex("image-bytes")
        let first = store.recordLocalImage(data: data, sha: sha, mimeType: "image/png", displayName: "shot.png")
        XCTAssertNotNil(first)
        XCTAssertEqual(first?.kind, ClipKind.image)
        XCTAssertEqual(first?.sha256, sha)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first!.localImagePath!))
        now += 500
        XCTAssertNil(store.recordLocalImage(data: data, sha: sha, mimeType: "image/png"))
        XCTAssertEqual(store.allRecords().count, 1)
        now += 2_000
        let second = store.recordLocalImage(data: data, sha: sha, mimeType: "image/png")
        XCTAssertEqual(second?.copyCount, 2)
        XCTAssertEqual(store.allRecords().count, 1)
        XCTAssertEqual(store.existingImageURL(sha: sha)?.path, first?.localImagePath)
    }

    // MARK: - Multi-device / cursors

    func testMultiDeviceSeqCollisionKeptSeparate() {
        let (store, _) = makeStore()
        store.nowProvider = { 10_000 }
        XCTAssertNotNil(store.upsertRemoteWireItem(deviceID: "phoneA", item: wireItem(seq: 5, key: "t:a", text: "A")))
        XCTAssertNotNil(store.upsertRemoteWireItem(deviceID: "phoneB", item: wireItem(seq: 5, key: "t:b", text: "B")))
        let records = store.allRecords()
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(Set(records.map(\.sourceDeviceID)), ["phoneA", "phoneB"])
        XCTAssertEqual(records.filter { $0.remoteSeq == 5 }.count, 2)
    }

    func testQuickSeqGapAndDeltaCursorReset() {
        let (store, _) = makeStore()
        store.nowProvider = { 10_000 }
        XCTAssertFalse(store.recordQuickSeq(deviceID: "d", seq: 1))
        XCTAssertFalse(store.recordQuickSeq(deviceID: "d", seq: 2))
        XCTAssertTrue(store.recordQuickSeq(deviceID: "d", seq: 4))
        let gapCursor = store.cursor(deviceID: "d")
        XCTAssertEqual(gapCursor.contiguousSeq, 2)
        XCTAssertEqual(gapCursor.seenSeqs, [4])
        XCTAssertFalse(store.recordQuickSeq(deviceID: "d", seq: 3))
        let closed = store.cursor(deviceID: "d")
        XCTAssertEqual(closed.contiguousSeq, 4)
        XCTAssertTrue(closed.seenSeqs.isEmpty)
        XCTAssertFalse(store.recordQuickSeq(deviceID: "d", seq: 4))

        XCTAssertNotNil(store.upsertRemoteWireItem(deviceID: "d", item: wireItem(seq: 10, key: "t:x", text: "x")))
        XCTAssertNotNil(store.upsertRemoteWireItem(deviceID: "other", item: wireItem(seq: 10, key: "t:y", text: "y")))
        let applied = store.applyDeltaCursor(deviceID: "d", seqs: [10], latestSeq: 10, pageComplete: true, nowMs: 5000)
        XCTAssertEqual(applied, .applied(ClipSyncCursor(deviceID: "d", contiguousSeq: 10, seenSeqs: [], lastSyncAtMs: 5000)))

        let incomplete = store.applyDeltaCursor(deviceID: "d", seqs: [12], latestSeq: 12, pageComplete: false, nowMs: 9000)
        XCTAssertEqual(incomplete, .applied(ClipSyncCursor(deviceID: "d", contiguousSeq: 10, seenSeqs: [12], lastSyncAtMs: 5000)))

        let reset = store.applyDeltaCursor(deviceID: "d", seqs: [], latestSeq: 2, pageComplete: true, nowMs: 9000)
        XCTAssertEqual(reset, .reset)
        XCTAssertEqual(store.cursor(deviceID: "d"), ClipSyncCursor(deviceID: "d"))
        let remaining = store.allRecords()
        XCTAssertEqual(remaining.count, 1)
        XCTAssertEqual(remaining.first?.sourceDeviceID, "other")
    }

    func testQuickImageDeltaRacePreservesPathAndReplacesCollision() throws {
        let (store, _) = makeStore()
        store.nowProvider = { 10_000 }
        let sha = ClipTextClassifier.sha256Hex("quick-image")
        let remote = wireItem(seq: 10, key: "i:\(sha)", kind: ClipKind.image, byteSize: 1024)
        XCTAssertNotNil(store.upsertRemoteWireItem(deviceID: "d", item: remote))

        // Delta row arrived first without cache path: quick frame still copies once.
        let quick1 = store.upsertRemoteQuickImage(deviceID: "d", seq: 10, lastCopiedAtMs: 1100, sha: sha, byteSize: 1024)
        XCTAssertEqual(quick1.changed, true)
        XCTAssertNil(quick1.record?.localImagePath)

        let file = try XCTUnwrap(store.cacheImage(Data([1, 2, 3]), sha: sha, mimeType: "image/png"))
        store.updateLocalImagePath(quick1.record!.id, path: file.path)

        // Duplicate quick frame after cache is a no-op.
        let quick2 = store.upsertRemoteQuickImage(deviceID: "d", seq: 10, lastCopiedAtMs: 1100, sha: sha, byteSize: 1024)
        XCTAssertEqual(quick2.changed, false)

        // Delta metadata enrichment keeps local path.
        let enriched = wireItem(
            seq: 10,
            key: "i:\(sha)",
            kind: ClipKind.image,
            origin: ClipOrigin.screenshot,
            lastCopied: 1100,
            byteSize: 2048
        )
        let updated = store.upsertRemoteWireItem(deviceID: "d", item: enriched)
        XCTAssertEqual(updated?.localImagePath, file.path)
        XCTAssertEqual(updated?.origin, ClipOrigin.screenshot)
        XCTAssertEqual(updated?.byteSize, 2048)

        // A quick frame at the same seq with a different hash replaces the row.
        let sha2 = ClipTextClassifier.sha256Hex("other")
        let replaced = store.upsertRemoteQuickImage(deviceID: "d", seq: 10, lastCopiedAtMs: 1200, sha: sha2, byteSize: 5)
        XCTAssertEqual(replaced.changed, true)
        XCTAssertEqual(replaced.record?.dedupeKey, "i:\(sha2)")
        XCTAssertEqual(store.allRecords().count, 1)
    }

    func testRemoteTextRecopyBumpsWithoutDuplicating() {
        let (store, _) = makeStore()
        store.nowProvider = { 10_000 }
        let first = store.upsertRemoteQuickText(deviceID: "d", seq: 1, lastCopiedAtMs: 1000, text: "hello")
        XCTAssertEqual(first.changed, true)
        XCTAssertEqual(first.record?.copyCount, 1)
        let same = store.upsertRemoteQuickText(deviceID: "d", seq: 1, lastCopiedAtMs: 1000, text: "hello")
        XCTAssertEqual(same.changed, false)
        let bumped = store.upsertRemoteQuickText(deviceID: "d", seq: 2, lastCopiedAtMs: 5000, text: "hello")
        XCTAssertEqual(bumped.changed, true)
        XCTAssertEqual(bumped.record?.copyCount, 2)
        XCTAssertEqual(bumped.record?.firstCopiedAtMs, 1000)
        XCTAssertEqual(store.allRecords().count, 1)
    }

    // MARK: - AppModel feed / sensitive / retention

    @MainActor
    func testSensitiveFeedMaskResolveAndMacPushFilter() throws {
        let (store, _) = makeStore()
        store.nowProvider = { 10_000 }
        let suite = "ClipSyncTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: defaults, startsControlServer: false, clipStore: store)

        XCTAssertNotNil(store.recordLocalText("copied on mac"))
        let secret = wireItem(
            seq: 6,
            key: "t:secret",
            text: "password: hunter2",
            origin: ClipOrigin.phoneCopy,
            lastCopied: 9_500,
            sensitive: true
        )
        let secretRecord = try XCTUnwrap(store.upsertRemoteWireItem(deviceID: "phone", item: secret))
        XCTAssertTrue(secretRecord.isSensitive)
        let pushed = wireItem(
            seq: 7,
            key: "t:pushed",
            text: "from mac",
            origin: ClipOrigin.macPush,
            lastCopied: 9_000
        )
        XCTAssertNotNil(store.upsertRemoteWireItem(deviceID: "phone", item: pushed))
        model.publishClipboardState()

        XCTAssertEqual(model.visibleClipRecords.map(\.dedupeKey), [secretRecord.dedupeKey])
        let feed = model.clipFeed
        XCTAssertEqual(feed.count, 1)
        let display = try XCTUnwrap(feed.first?.text)
        XCTAssertEqual(display, secretRecord.maskedText)
        XCTAssertFalse(display.contains("hunter2"))
        XCTAssertEqual(model.resolveClipText(display), "password: hunter2")
        XCTAssertEqual(model.clipboardHistory, ["password: hunter2"])
    }

    @MainActor
    func testRetentionSetterClampsAndPersists() {
        let (store, _) = makeStore()
        let suite = "ClipSyncTests-Ret-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: defaults, startsControlServer: false, clipStore: store)

        model.setClipRetentionHours(1)
        XCTAssertEqual(model.clipRetentionHours, 24)
        XCTAssertEqual(defaults.integer(forKey: AppModel.Keys.clipRetentionHours), 24)
        XCTAssertEqual(store.retentionHours, 24)

        model.setClipRetentionHours(300)
        XCTAssertEqual(model.clipRetentionHours, 168)
        XCTAssertEqual(defaults.integer(forKey: AppModel.Keys.clipRetentionHours), 168)
        XCTAssertEqual(store.retentionHours, 168)
    }

    @MainActor
    func testLocalImageLazyEnsureReturnsNilWhenMissing() async throws {
        let (store, _) = makeStore()
        let suite = "ClipSyncTests-Img-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: defaults, startsControlServer: false, clipStore: store)
        let sha = ClipTextClassifier.sha256Hex("missing")
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let remoteImage = wireItem(
            seq: 1,
            key: "i:\(sha)",
            kind: ClipKind.image,
            origin: ClipOrigin.phoneCopy,
            lastCopied: nowMs,
            byteSize: 2
        )
        _ = try XCTUnwrap(store.upsertRemoteWireItem(deviceID: "phone", item: remoteImage))
        model.publishClipboardState()
        let first = try XCTUnwrap(model.clipFeed.first)
        let image = try XCTUnwrap(first.imageCard)
        let url = await model.ensureImageFile(for: image)
        XCTAssertNil(url)
    }
}
