import CoreSpotlight
import Foundation

struct PhoneInstalledApp: Codable, Equatable, Identifiable, Sendable {
    let pkg: String
    let label: String
    let versionCode: Int64

    var id: String { pkg }

    enum CodingKeys: String, CodingKey {
        case pkg = "p"
        case label = "l"
        case versionCode = "iv"
    }
}

enum PhoneAppListFetchResult {
    case updated(version: String, apps: [PhoneInstalledApp])
    case unchanged
    case failed
}

private struct PhoneAppListPayload: Codable {
    let v: String
    let apps: [PhoneInstalledApp]
}

/// Indexes installed launcher apps from the connected Android device into
/// CoreSpotlight so users can search e.g. "Zomato" and open it in single-app
/// Mirror without a Spotlight extension or paid Apple Developer certificate.
final class SpotlightAppIndexer {
    static let shared = SpotlightAppIndexer()
    static let domainIdentifier = "in.sj010.adbble.apps"
    static let identifierPrefix = "adbble.app."

    private struct IndexedFingerprint: Equatable {
        let label: String
        let versionCode: Int64
        let deviceName: String
        let thumbnailPath: String?
    }

    private let index = CSSearchableIndex.default()
    private let queue = DispatchQueue(label: "in.sj010.adbble.spotlight", qos: .utility)
    private var lastIndexed: [String: IndexedFingerprint] = [:]

    private init() {}

    static func package(from activity: NSUserActivity) -> String? {
        guard activity.activityType == CSSearchableItemActionType,
              let identifier = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
              identifier.hasPrefix(identifierPrefix)
        else { return nil }
        let pkg = String(identifier.dropFirst(identifierPrefix.count))
        return pkg.isEmpty ? nil : pkg
    }

    static func fetchAppList(
        lastVersion: String?,
        endpoint: Endpoint?,
        httpPort: Int,
        l2capFetcher: ((String) async -> Data?)?
    ) async -> PhoneAppListFetchResult {
        var path = "/app/list"
        if let lastVersion, !lastVersion.isEmpty {
            var comps = URLComponents()
            comps.path = "/app/list"
            comps.queryItems = [URLQueryItem(name: "v", value: lastVersion)]
            if let encoded = comps.string { path = encoded }
        }

        if let endpoint, httpPort > 0,
           let url = URL(string: "http://\(endpoint.ip):\(httpPort)\(path)") {
            let key = PhoneHttp.httpKey(ip: endpoint.ip, port: httpPort)
            if !PhoneHttp.shouldSkipHttp(key) {
                var req = URLRequest(url: url, timeoutInterval: 4.0)
                PhoneHttp.authorize(&req)
                do {
                    let (data, resp) = try await URLSession.shared.data(for: req)
                    let status = (resp as? HTTPURLResponse)?.statusCode
                    PhoneHttp.recordHttpStatus(key, status: status)
                    if status == 304 {
                        return .unchanged
                    }
                    if let status, (200...299).contains(status), !data.isEmpty,
                       let payload = try? JSONDecoder().decode(PhoneAppListPayload.self, from: data) {
                        return .updated(version: payload.v, apps: payload.apps)
                    }
                } catch {
                    if (error as NSError?)?.code != NSURLErrorCancelled {
                        PhoneHttp.recordHttp(key, reachable: false)
                    }
                }
            }
        }

        if let l2capFetcher, let data = await l2capFetcher(path), !data.isEmpty,
           let payload = try? JSONDecoder().decode(PhoneAppListPayload.self, from: data) {
            return .updated(version: payload.v, apps: payload.apps)
        }
        return .failed
    }

    func sync(apps: [PhoneInstalledApp], deviceName: String) {
        let available = CSSearchableIndex.isIndexingAvailable()
        guard available else {
            PersistentLogStore.shared.log("spotlight · indexing unavailable")
            return
        }
        queue.async { [weak self] in
            guard let self else { return }
            let trimmedName = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayDevice = trimmedName.isEmpty ? "Android" : trimmedName
            var toIndex: [CSSearchableItem] = []
            var nextFingerprints: [String: IndexedFingerprint] = [:]
            nextFingerprints.reserveCapacity(apps.count)

            for app in apps {
                let hash = CborCodec.appHash16(app.pkg)
                let thumbURL = IconCache.shared.spotlightThumbnailURL(for: hash, expectedVersion: app.versionCode)
                let fp = IndexedFingerprint(
                    label: app.label,
                    versionCode: app.versionCode,
                    deviceName: displayDevice,
                    thumbnailPath: thumbURL?.path
                )
                nextFingerprints[app.pkg] = fp
                if self.lastIndexed[app.pkg] != fp {
                    toIndex.append(Self.makeItem(app: app, deviceName: displayDevice, thumbnailURL: thumbURL))
                }
            }

            let removedIDs = self.lastIndexed.keys
                .filter { nextFingerprints[$0] == nil }
                .map { Self.identifierPrefix + $0 }
            self.lastIndexed = nextFingerprints

            if !removedIDs.isEmpty {
                self.index.deleteSearchableItems(withIdentifiers: removedIDs) { err in
                    if let err {
                        PersistentLogStore.shared.log("spotlight · delete error: \(err.localizedDescription)")
                    }
                }
            }
            if !toIndex.isEmpty {
                // Chunk batches sequentially so embedded thumbnailData stays below corespotlightd's XPC size limit.
                self.indexBatches(toIndex, offset: 0, batchSize: 20, indexedCount: 0, firstError: nil)
            }
        }
    }

    private func indexBatches(
        _ items: [CSSearchableItem],
        offset: Int,
        batchSize: Int,
        indexedCount: Int,
        firstError: Error?
    ) {
        guard offset < items.count else {
            if let firstError {
                PersistentLogStore.shared.log(
                    "spotlight · indexed \(indexedCount)/\(items.count) apps (err: \(firstError.localizedDescription))"
                )
            } else {
                PersistentLogStore.shared.log("spotlight · indexed \(indexedCount) apps")
            }
            return
        }
        let end = min(offset + batchSize, items.count)
        let chunk = Array(items[offset..<end])
        index.indexSearchableItems(chunk) { [weak self] err in
            guard let self else { return }
            let nextCount = err == nil ? indexedCount + chunk.count : indexedCount
            let nextErr = firstError ?? err
            self.indexBatches(items, offset: end, batchSize: batchSize, indexedCount: nextCount, firstError: nextErr)
        }
    }

    func updateIcon(for app: PhoneInstalledApp, deviceName: String) {
        queue.async { [weak self] in
            guard let self else { return }
            let trimmedName = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayDevice = trimmedName.isEmpty ? "Android" : trimmedName
            let hash = CborCodec.appHash16(app.pkg)
            let thumbURL = IconCache.shared.spotlightThumbnailURL(for: hash, expectedVersion: app.versionCode)
            let fp = IndexedFingerprint(
                label: app.label,
                versionCode: app.versionCode,
                deviceName: displayDevice,
                thumbnailPath: thumbURL?.path
            )
            guard self.lastIndexed[app.pkg] != fp else { return }
            self.lastIndexed[app.pkg] = fp
            let item = Self.makeItem(app: app, deviceName: displayDevice, thumbnailURL: thumbURL)
            self.index.indexSearchableItems([item]) { err in
                if let err {
                    PersistentLogStore.shared.log("spotlight · icon update failed for \(app.pkg): \(err.localizedDescription)")
                } else {
                    PersistentLogStore.shared.log("spotlight · updated icon for \(app.pkg)")
                }
            }
        }
    }

    func clear() {
        queue.async { [weak self] in
            guard let self else { return }
            self.lastIndexed.removeAll()
            self.index.deleteSearchableItems(withDomainIdentifiers: [Self.domainIdentifier]) { _ in }
        }
    }

    private static func makeItem(
        app: PhoneInstalledApp,
        deviceName: String,
        thumbnailURL: URL?
    ) -> CSSearchableItem {
        let attrs = CSSearchableItemAttributeSet(contentType: .content)
        attrs.title = app.label
        attrs.displayName = app.label
        attrs.contentDescription = "Android · \(deviceName) · Open in Mirror"
        attrs.keywords = [app.label, app.pkg, "Android", deviceName, "Mirror"]
        if let thumbnailURL, let data = try? Data(contentsOf: thumbnailURL) {
            attrs.thumbnailData = data
        }

        let item = CSSearchableItem(
            uniqueIdentifier: identifierPrefix + app.pkg,
            domainIdentifier: domainIdentifier,
            attributeSet: attrs
        )
        item.expirationDate = .distantFuture
        return item
    }
}
