import AppKit
import Foundation

extension IconCache {
    func fetchAssetUncoalesced(
        path: String,
        endpoint: Endpoint?,
        httpPort: Int,
        l2capFetcher: ((String) async -> Data?)?
    ) async -> Data? {
        if let endpoint, endpoint.isDiscovered, httpPort > 0,
           let url = URL(string: "http://\(endpoint.ip):\(httpPort)\(path)") {
            let key = PhoneHttp.httpKey(ip: endpoint.ip, port: httpPort)
            if !PhoneHttp.shouldSkipHttp(key) {
                var req = URLRequest(url: url)
                // Idle-timeout semantics: slow-but-progressing transfers keep resetting it.
                req.timeoutInterval = PhoneHttp.idleTimeout
                PhoneHttp.authorize(&req)
                do {
                    let (data, resp) = try await URLSession.shared.data(for: req)
                    PhoneHttp.recordHttpStatus(key, status: (resp as? HTTPURLResponse)?.statusCode)
                    if let http = resp as? HTTPURLResponse,
                       (200...299).contains(http.statusCode),
                       !data.isEmpty {
                        return data
                    }
                } catch {
                    // Cancellation is not a transport failure; counting it
                    // would trip the breaker for work nobody wants anymore.
                    if (error as NSError?)?.code != NSURLErrorCancelled {
                        PhoneHttp.recordHttp(key, reachable: false)
                    }
                }
            }
        }
        if let l2capFetcher, let data = await l2capFetcher(path), !data.isEmpty {
            return data
        }
        return nil
    }

    /// Parses `ICNB` binary sprite bundle from `/app/icons?pkgs=...`.
    func parseAndStoreSpriteBundle(
        _ data: Data,
        metadata: [(pkg: String, hash: UInt16, label: String, versionCode: Int64)]
    ) -> Int {
        let bytes = [UInt8](data)
        guard bytes.count >= 6,
              bytes[0] == 0x49, bytes[1] == 0x43, bytes[2] == 0x4E, bytes[3] == 0x42
        else { return 0 }

        let count = Int(bytes[4]) << 8 | Int(bytes[5])
        var pos = 6
        var stored = 0
        var storedPkgs: [String] = []
        let labelByPkg = Dictionary(uniqueKeysWithValues: metadata.map { ($0.pkg, $0.label) })

        queue.sync {
            for _ in 0..<count {
                guard pos < bytes.count else { break }
                let pkgLen = Int(bytes[pos])
                pos += 1
                guard pos + pkgLen + 8 <= bytes.count else { break }
                let pkg = String(bytes: bytes[pos..<(pos + pkgLen)], encoding: .utf8) ?? ""
                pos += pkgLen
                let ver = Int64(UInt32(bytes[pos]) << 24 | UInt32(bytes[pos + 1]) << 16 | UInt32(bytes[pos + 2]) << 8 | UInt32(bytes[pos + 3]))
                pos += 4
                let pngLen = Int(UInt32(bytes[pos]) << 24 | UInt32(bytes[pos + 1]) << 16 | UInt32(bytes[pos + 2]) << 8 | UInt32(bytes[pos + 3]))
                pos += 4
                guard pngLen > 0, pos + pngLen <= bytes.count else { break }
                let pngData = Data(bytes[pos..<(pos + pngLen)])
                pos += pngLen

                let hash = CborCodec.appHash16(pkg)
                let key = Self.hexKey(hash)
                let fileURL = appIconsDir.appendingPathComponent("\(key).png")
                try? pngData.write(to: fileURL, options: .atomic)
                manifest[key] = ManifestEntry(
                    pkg: pkg,
                    label: labelByPkg[pkg] ?? pkg,
                    versionCode: ver,
                    fetchedAt: Date()
                )
                nsImageCache.removeValue(forKey: key)
                marbleIconCache.removeValue(forKey: key)
                stored += 1
                storedPkgs.append(pkg)
            }
            if stored > 0 { saveManifest() }
        }
        if !storedPkgs.isEmpty, let onAppIconStored {
            DispatchQueue.main.async {
                for pkg in storedPkgs { onAppIconStored(pkg) }
            }
        }
        return stored
    }
}
