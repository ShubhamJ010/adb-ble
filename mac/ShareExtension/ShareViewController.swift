import AppKit
import UniformTypeIdentifiers

/// Finder's Share menu / Share button entry for ADB BLE (ADR-008).
///
/// The extension does not open a socket or wake the Android: it passes the file
/// paths to the menu bar app through its `adbble://share` URL and dismisses. A
/// 256 MB folder share is therefore a hand-off, not a copy.
///
/// It is sandboxed (PlugInKit rejects anything else) and only has user-selected
/// read access, which is all the host-granted file URLs need.
@objc(ShareViewController)
final class ShareViewController: NSViewController {
    private let status = NSTextField(labelWithString: "Sending to Android…")

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 92))
        status.frame = NSRect(x: 16, y: 36, width: 288, height: 20)
        status.alignment = .center
        status.font = .systemFont(ofSize: 13, weight: .medium)
        root.addSubview(status)
        view = root
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        collect()
    }

    private func collect() {
        let attachments = (extensionContext?.inputItems as? [NSExtensionItem])?
            .flatMap { $0.attachments ?? [] } ?? []
        let providers = attachments.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }
        guard !providers.isEmpty else {
            finish("Nothing to send")
            return
        }

        let lock = NSLock()
        var urls: [URL] = []
        let group = DispatchGroup()
        for provider in providers {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                defer { group.leave() }
                let url: URL?
                if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else if let itemURL = item as? URL {
                    url = itemURL
                } else if let string = item as? String {
                    url = URL(string: string)
                } else {
                    url = nil
                }
                guard let url, url.isFileURL else { return }
                lock.lock()
                urls.append(url)
                lock.unlock()
            }
        }

        group.notify(queue: .main) { [weak self] in
            guard let self else { return }
            guard !urls.isEmpty else {
                self.finish("Nothing to send")
                return
            }
            self.handOff(paths: urls.map(\.path)) { [weak self] ok in
                self?.finish(ok ? "Sent to Android" : "Could not hand off")
            }
        }
    }

    /// Paths ride in the URL, so a sandboxed extension never writes outside its
    /// container and the app cannot read a stale inbox file.
    private func handOff(paths: [String], completion: @escaping (Bool) -> Void) {
        guard let data = try? JSONSerialization.data(withJSONObject: paths) else {
            completion(false)
            return
        }
        var components = URLComponents()
        components.scheme = "adbble"
        components.host = "share"
        components.queryItems = [
            URLQueryItem(name: "paths", value: data.base64EncodedString())
        ]
        guard let url = components.url else {
            completion(false)
            return
        }
        extensionContext?.open(url) { ok in
            completion(ok)
        }
    }

    private func finish(_ message: String) {
        status.stringValue = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.extensionContext?.completeRequest(returningItems: nil)
        }
    }
}
