import AppKit
import UniformTypeIdentifiers

/// Finder's Share menu / Share button entry for ADB BLE (ADR-008).
///
/// macOS always puts a share extension's view controller on screen, so this is
/// that sheet: a compact row naming what is being handed over and how far the
/// hand-off got. It does not fight the host with an empty view and it does not
/// pretend to be the transfer — it opens no socket and wakes no Android, it
/// passes the paths to the menu bar app in `adbble://share`, and the app's
/// transfer pill is what reports the actual transfer.
///
/// It is sandboxed (PlugInKit rejects anything else) and only has user-selected
/// read access, which is all the host-granted file URLs need.
@objc(ShareViewController)
final class ShareViewController: NSViewController {
    private static let sheetSize = NSSize(width: 380, height: 96)

    private let tile = NSView()
    private let tileGlyph = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "Preparing…")
    private let detailLabel = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private let statusLabel = NSTextField(labelWithString: "Preparing…")

    private var hasStarted = false

    override func loadView() {
        let root = NSView(frame: NSRect(origin: .zero, size: Self.sheetSize))
        preferredContentSize = Self.sheetSize

        // The item's own tile, a circle like the transfer pill's tile.
        tile.wantsLayer = true
        tile.layer?.cornerRadius = 17
        tile.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.16).cgColor
        tile.frame = NSRect(x: 14, y: 31, width: 34, height: 34)
        root.addSubview(tile)

        tileGlyph.contentTintColor = .controlAccentColor
        tileGlyph.imageScaling = .scaleProportionallyDown
        tileGlyph.frame = tile.bounds
        tileGlyph.autoresizingMask = [.width, .height]
        tile.addSubview(tileGlyph)
        setGlyph(isFolder: false)

        nameLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.frame = NSRect(x: 58, y: 50, width: 140, height: 18)
        root.addSubview(nameLabel)

        detailLabel.font = .systemFont(ofSize: 11)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.frame = NSRect(x: 58, y: 31, width: 140, height: 15)
        root.addSubview(detailLabel)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.frame = NSRect(x: 210, y: 41, width: 14, height: 14)
        root.addSubview(spinner)
        spinner.startAnimation(nil)

        statusLabel.font = .systemFont(ofSize: 11, weight: .medium)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.frame = NSRect(x: 230, y: 41, width: 136, height: 15)
        root.addSubview(statusLabel)

        root.setAccessibilityElement(true)
        view = root
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        start()
    }

    /// A host that only calls `viewDidAppear` still gets the same one-shot run.
    override func viewDidAppear() {
        super.viewDidAppear()
        start()
    }

    private func start() {
        guard !hasStarted else { return }
        hasStarted = true
        collect()
    }

    // MARK: - Collect

    private func collect() {
        let attachments = (extensionContext?.inputItems as? [NSExtensionItem])?
            .flatMap { $0.attachments ?? [] } ?? []
        // Finder advertises files and folders as `public.file-url`; fall back to
        // `public.item` so a provider that only registers its own UTI still loads.
        let providers = attachments.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                || $0.hasItemConformingToTypeIdentifier(UTType.item.identifier)
        }
        guard !providers.isEmpty else {
            nothingToSend()
            return
        }

        let lock = NSLock()
        var urls: [URL] = []
        let group = DispatchGroup()
        for provider in providers {
            group.enter()
            Self.loadFileURL(from: provider) { url in
                if let url {
                    lock.lock()
                    urls.append(url)
                    lock.unlock()
                }
                group.leave()
            }
        }

        group.notify(queue: .main) { [weak self] in
            guard let self else { return }
            guard !urls.isEmpty else {
                self.nothingToSend()
                return
            }
            self.describe(urls)
            self.handOff(paths: urls.map(\.path))
        }
    }

    /// A provider may hand back `Data`, a `URL` or a `String` for the same type,
    /// and older hosts only register the item's own UTI, so try both identifiers.
    private static func loadFileURL(from provider: NSItemProvider, completion: @escaping (URL?) -> Void) {
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            if let url = fileURL(from: item) {
                completion(url)
                return
            }
            provider.loadItem(forTypeIdentifier: UTType.item.identifier, options: nil) { fallback, _ in
                completion(fileURL(from: fallback))
            }
        }
    }

    private static func fileURL(from item: NSSecureCoding?) -> URL? {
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
        guard let url, url.isFileURL else { return nil }
        return url
    }

    /// Names what is leaving: the item, its kind and its size, so the sheet says
    /// more than "Sent to Android" ever did.
    private func describe(_ urls: [URL]) {
        let isFolder = urls.count == 1 && (try? urls[0].resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        setGlyph(isFolder: isFolder || urls.count > 1)
        nameLabel.stringValue = urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) items"
        detailLabel.stringValue = detail(for: urls, isFolder: isFolder)
    }

    private func detail(for urls: [URL], isFolder: Bool) -> String {
        let bytes = urls.reduce(Int64(0)) { $0 + Self.byteCount(of: $1) }
        if isFolder { return "Folder" }
        guard bytes > 0 else { return urls.count > 1 ? "\(urls.count) files" : "File" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private static func byteCount(of url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }

    private func setGlyph(isFolder: Bool) {
        tileGlyph.image = NSImage(
            systemSymbolName: isFolder ? "folder.fill" : "doc.fill",
            accessibilityDescription: nil
        )
        tileGlyph.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
    }

    // MARK: - Hand-off

    private func handOff(paths: [String]) {
        statusLabel.stringValue = "Sending to Android…"
        guard let data = try? JSONSerialization.data(withJSONObject: paths) else {
            fail("Could not prepare")
            return
        }
        var components = URLComponents()
        components.scheme = "adbble"
        components.host = "share"
        components.queryItems = [
            URLQueryItem(name: "paths", value: data.base64EncodedString())
        ]
        guard let url = components.url else {
            fail("Could not prepare")
            return
        }
        // Share extensions are not always allowed to forward `open` to the host,
        // so LaunchServices is the fallback that actually launches the app.
        extensionContext?.open(url) { [weak self] ok in
            DispatchQueue.main.async {
                guard let self else { return }
                if ok {
                    self.handedOff()
                } else if NSWorkspace.shared.open(url) {
                    self.handedOff()
                } else {
                    self.fail("Couldn't open AdbBle")
                }
            }
        }
    }

    /// The app now owns the transfer and its pill shows the progress, so the
    /// sheet only confirms the hand-off and steps out of the way.
    private func handedOff() {
        stopSpinner()
        statusLabel.stringValue = "Handed to AdbBle"
        close(after: 0.6)
    }

    private func fail(_ message: String) {
        stopSpinner()
        statusLabel.textColor = .systemRed
        statusLabel.stringValue = message
        close(after: 2.4)
    }

    private func nothingToSend() {
        nameLabel.stringValue = "Nothing to send"
        detailLabel.stringValue = ""
        statusLabel.stringValue = ""
        stopSpinner()
        close(after: 1.8)
    }

    private func stopSpinner() {
        spinner.stopAnimation(nil)
        spinner.isHidden = true
    }

    private func close(after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.extensionContext?.completeRequest(returningItems: nil)
        }
    }
}
