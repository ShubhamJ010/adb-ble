import AppKit
import dnssd
import Foundation
import NetFS

enum StorageMountError: LocalizedError {
    case failed(Int32)
    case noMountPoint

    var errorDescription: String? {
        switch self {
        case .failed(let code):
            return "macOS could not mount the phone share (status \(code)). Keep the phone unlocked and retry."
        case .noMountPoint:
            return "the phone share mounted but macOS reported no mount point"
        }
    }
}

/// Registers a local-only `.local` A-record (`127.0.0.1`) and `_webdav._tcp`
/// service via `dnssd` (`kDNSServiceInterfaceIndexLocalOnly`), so Finder's
/// Locations sidebar shows the phone's name instead of `127.0.0.1` without
/// touching `/etc/hosts`, requiring root, or exposing anything on the LAN.
final class LocalBonjourHost {
    let fqdn: String
    private let queue = DispatchQueue(label: "in.sj010.adbble.dnssd")
    private let lock = NSLock()
    private var connRef: DNSServiceRef?
    private var svcRef: DNSServiceRef?
    private var deviceInfoRef: DNSServiceRef?
    private var recordRef: DNSRecordRef?
    private var stopped = false

    static func hostLabel(from shareName: String) -> String {
        let folded = shareName.replacingOccurrences(of: "'", with: "")
        var label = ""
        var lastWasDash = false
        for scalar in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar), scalar.isASCII {
                label.unicodeScalars.append(scalar)
                lastWasDash = false
            } else if !lastWasDash, !label.isEmpty {
                label.append("-")
                lastWasDash = true
            }
            if label.count >= 63 { break }
        }
        let trimmed = label.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return trimmed.isEmpty ? "Phone" : trimmed
    }

    init?(shareName: String, port: UInt16) {
        let label = Self.hostLabel(from: shareName)
        let fqdn = "\(label).local"
        self.fqdn = fqdn

        var conn: DNSServiceRef?
        guard DNSServiceCreateConnection(&conn) == DNSServiceErrorType(kDNSServiceErr_NoError), let conn else {
            return nil
        }

        let ready = DispatchSemaphore(value: 0)
        final class CallbackBox {
            let sem: DispatchSemaphore
            var status = DNSServiceErrorType(kDNSServiceErr_Unknown)
            init(_ sem: DispatchSemaphore) { self.sem = sem }
        }
        let box = CallbackBox(ready)
        let boxPtr = Unmanaged.passRetained(box).toOpaque()

        var rec: DNSRecordRef?
        let addr: [UInt8] = [127, 0, 0, 1]
        let recErr = addr.withUnsafeBytes { ptr in
            DNSServiceRegisterRecord(
                conn,
                &rec,
                DNSServiceFlags(kDNSServiceFlagsShared),
                kDNSServiceInterfaceIndexLocalOnly,
                fqdn,
                UInt16(kDNSServiceType_A),
                UInt16(kDNSServiceClass_IN),
                4,
                ptr.baseAddress,
                120,
                { _, _, _, errorCode, context in
                    guard let context else { return }
                    let b = Unmanaged<CallbackBox>.fromOpaque(context).takeRetainedValue()
                    b.status = errorCode
                    b.sem.signal()
                },
                boxPtr
            )
        }
        guard recErr == DNSServiceErrorType(kDNSServiceErr_NoError) else {
            Unmanaged<CallbackBox>.fromOpaque(boxPtr).release()
            DNSServiceRefDeallocate(conn)
            return nil
        }
        DNSServiceSetDispatchQueue(conn, queue)
        self.connRef = conn
        self.recordRef = rec

        if ready.wait(timeout: .now() + 1.5) == .timedOut || box.status != DNSServiceErrorType(kDNSServiceErr_NoError) {
            stop()
            return nil
        }

        let encodedShare = shareName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "Phone"
        if let webdav = registerService(
            type: "_webdav._tcp",
            name: shareName,
            fqdn: fqdn,
            port: port,
            txtEntry: "path=/\(encodedShare)/"
        ) {
            self.svcRef = webdav
        }
        // Advertise device model over local-only Bonjour so Finder's Locations
        // sidebar resolves a phone SF Symbol instead of the generic Mac monitor.
        // Note: port must be non-zero or mDNSResponder hides it from Browse.
        if let deviceInfo = registerService(
            type: "_device-info._tcp",
            name: label,
            fqdn: fqdn,
            port: port,
            txtEntry: "model=iPhone16,1"
        ) {
            self.deviceInfoRef = deviceInfo
        }
    }

    private func registerService(
        type: String,
        name: String,
        fqdn: String,
        port: UInt16,
        txtEntry: String
    ) -> DNSServiceRef? {
        var txtData = Data()
        if let bytes = txtEntry.data(using: .utf8), bytes.count < 255 {
            txtData.append(UInt8(bytes.count))
            txtData.append(bytes)
        }
        var ref: DNSServiceRef?
        let err: DNSServiceErrorType = txtData.withUnsafeBytes { raw in
            DNSServiceRegister(
                &ref,
                0,
                kDNSServiceInterfaceIndexLocalOnly,
                name,
                type,
                "local",
                fqdn,
                port.bigEndian,
                UInt16(txtData.count),
                txtData.isEmpty ? nil : raw.baseAddress,
                nil,
                nil
            )
        }
        guard err == DNSServiceErrorType(kDNSServiceErr_NoError), let ref else { return nil }
        DNSServiceSetDispatchQueue(ref, queue)
        return ref
    }

    func stop() {
        lock.lock()
        guard !stopped else {
            lock.unlock()
            return
        }
        stopped = true
        let svc = svcRef
        let dev = deviceInfoRef
        let conn = connRef
        svcRef = nil
        deviceInfoRef = nil
        connRef = nil
        recordRef = nil
        lock.unlock()

        if let dev { DNSServiceRefDeallocate(dev) }
        if let svc { DNSServiceRefDeallocate(svc) }
        if let conn { DNSServiceRefDeallocate(conn) }
    }

    deinit {
        stop()
    }
}

/// Native mount of the loopback WebDAV origin (ADR-007).
///
/// `NetFSMountURLSync` goes through the same helper Finder uses, so a user mount
/// appears under `/Volumes` without root and without a kext.
enum StorageMount {
    /// Normalizes a BLE device name into a safe WebDAV share/volume name.
    static func sanitizedShareName(_ raw: String?) -> String {
        let cleaned = (raw ?? "")
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Phone Storage" : cleaned
    }

    /// Mounts the loopback share under `/Volumes/<shareName>`. Passing a share
    /// path in the URL makes NetFS name the mounted volume after the phone
    /// instead of `127.0.0.1`, without requiring root on `/Volumes`.
    static func mount(port: UInt16, shareName: String, host: String = "127.0.0.1") throws -> String {
        let safeName = sanitizedShareName(shareName)
        let encodedShare = safeName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "Phone"
        // Credentials ride in the URL on purpose: NetAuthAgent sends them without
        // any UI, while a URL without them parks the mount behind a credentials
        // sheet ("Unsecured Connection"); cancelling that is -128. The server
        // ignores the header, and the listener is loopback-only.
        guard let url = URL(string: "http://guest:guest@\(host):\(port)/\(encodedShare)/") else {
            throw StorageMountError.failed(-1)
        }
        // "UIOption"/"NoUI" are kNAUIOptionKey/kNAUIOptionNoUI: C macros, not imported.
        // AllowLoopback permits mounting a `.local` alias that resolves to 127.0.0.1.
        let openOptions = NSMutableDictionary()
        openOptions["UIOption"] = "NoUI"
        openOptions["AllowLoopback"] = true

        var lastStatus: Int32 = 0
        // A retry rides out a previous unmount that is still settling.
        for attempt in 0..<2 {
            var mountpoints: Unmanaged<CFArray>?
            let status = NetFSMountURLSync(
                url as CFURL,
                nil, nil, nil,
                openOptions as CFMutableDictionary,
                nil,
                &mountpoints
            )
            if status == 0, let path = (mountpoints?.takeRetainedValue() as? [String])?.first {
                return path
            }
            lastStatus = status
            if attempt == 0 { Thread.sleep(forTimeInterval: 1) }
        }
        throw StorageMountError.failed(lastStatus)
    }

    /// Applies the `iphone.gen3` SF Symbol as the mounted volume's custom icon
    /// so Finder's sidebar shows a phone instead of the generic server monitor.
    /// Stored in `WebDavServer`'s ephemeral metadata (never written to `/sdcard`).
    @discardableResult
    static func applyPhoneIcon(to mountPath: String) -> Bool {
        let cfg = NSImage.SymbolConfiguration(pointSize: 420, weight: .regular)
            .applying(.init(hierarchicalColor: NSColor(srgbRed: 0.58, green: 0.58, blue: 0.60, alpha: 1.0)))
        guard let sym = NSImage(systemSymbolName: "iphone.gen3", accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg) else {
            return false
        }
        let canvas = NSImage(size: NSSize(width: 512, height: 512), flipped: false) { _ in
            let s = sym.size
            guard s.width > 0, s.height > 0 else { return false }
            let scale = min(440 / s.width, 440 / s.height)
            let w = s.width * scale
            let h = s.height * scale
            sym.draw(in: NSRect(x: (512 - w) / 2, y: (512 - h) / 2, width: w, height: h))
            return true
        }
        return NSWorkspace.shared.setIcon(canvas, forFile: mountPath, options: [])
    }

    /// Force-unmounts `path`, bounded in time.
    ///
    /// `umount` blocks in the kernel once the share's server is gone, and this
    /// runs on the caller's thread (quit, sleep, the storage toggle), so a dead
    /// mount must not be able to freeze the app. `diskutil` is only tried when
    /// `umount` reported failure — retrying a timed-out call just hangs again.
    /// Those wedged mounts are detached by `StorageMountDoctor` on next launch.
    static func unmount(path: String) {
        switch runTool("/sbin/umount", ["-f", path], timeout: 3) {
        case true:
            return
        case false:
            _ = runTool("/usr/sbin/diskutil", ["unmount", "force", path], timeout: 5)
        case nil:
            return
        }
    }

    /// `true` on success, `false` on a clean failure, `nil` when the tool had to
    /// be killed because it never returned.
    @discardableResult
    static func runTool(_ tool: String, _ arguments: [String], timeout: TimeInterval) -> Bool? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        guard (try? process.run()) != nil else { return false }
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            kill(process.processIdentifier, SIGKILL)
            return nil
        }
        return process.terminationStatus == 0
    }

}
