import AppKit
import QuickLookUI
import SwiftUI

/// Quick Look preview for `.apk` files (extension point
/// `com.apple.quicklook.preview`). Shows the app's own icon and the facts a
/// package installer would show, so an APK can be identified without installing
/// the Android SDK.
@objc(PreviewProvider)
final class PreviewProvider: NSViewController, QLPreviewingController {
    /// Quick Look inserts `view` into its own window before the preview starts,
    /// so the content is added as a subview. Replacing `view` makes the host
    /// report "extension failed during preview".
    private let container = NSView()

    override func loadView() {
        view = container
    }

    func preparePreviewOfFile(at url: URL, completionHandler handler: @escaping (Error?) -> Void) {
        let content: NSView
        do {
            let metadata = try ApkMetadata.read(url: url)
            content = NSHostingView(rootView: ApkCardView(metadata: metadata))
            preferredContentSize = NSSize(width: 680, height: 420)
        } catch {
            content = NSHostingView(rootView: ApkErrorView(message: error.localizedDescription))
            preferredContentSize = NSSize(width: 420, height: 200)
        }
        content.frame = container.bounds
        content.autoresizingMask = [.width, .height]
        container.addSubview(content)
        handler(nil)
    }
}

// MARK: - Card

private struct ApkCardView: View {
    let metadata: ApkMetadata

    var body: some View {
        // The Finder preview pane is far narrower than the Quick Look panel,
        // so stack the card there instead of letting the text column overflow.
        GeometryReader { proxy in
            if proxy.size.width >= 520 {
                regularCard
            } else {
                compactCard
            }
        }
    }

    private var regularCard: some View {
        HStack(alignment: .top, spacing: 34) {
            ApkTile(metadata: metadata, size: 152)
                .padding(.top, 6)

            VStack(alignment: .leading, spacing: 0) {
                nameBlock(titleSize: 24)
                detailLines()
            }
            .frame(maxWidth: 420, alignment: .leading)

            Spacer(minLength: 0)
        }
        .padding(36)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var compactCard: some View {
        // Fits the preview pane's fixed height: no "Last modified" line
        // (Finder shows Modified right below) and tighter spacing.
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 14) {
                ApkTile(metadata: metadata, size: 64)
                nameBlock(titleSize: 18)
            }
            detailLines(size: 12, compact: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private func nameBlock(titleSize: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(metadata.displayName)
                .font(.system(size: titleSize, weight: .bold))
                .lineLimit(2)
                .truncationMode(.middle)
            Text("Application")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.top, titleSize > 20 ? 16 : 4)
                .padding(.bottom, 6)
        }
    }

    /// All card rows. Compact (preview pane) drops Size / Last modified —
    /// Finder shows both right below the pane — and the Contents heading.
    @ViewBuilder
    private func detailLines(size: CGFloat = 13, compact: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if !metadata.packageName.isEmpty {
                InfoLine(key: "Package", value: metadata.packageName, size: size)
            }
            InfoLine(key: "Version", value: version, size: size)
            if let requirement {
                InfoLine(key: "Requires", value: requirement, size: size)
            }
            if let target {
                InfoLine(key: "Targets", value: target, size: size)
            }
            InfoLine(key: "Architectures", value: codeLine, size: size)
            InfoLine(key: "Signature", value: signature, size: size)
            if !compact {
                InfoLine(key: "Size", value: sizeLine, size: size)
                if let modified {
                    InfoLine(key: "Last modified", value: modified, size: size)
                }
                Text("Contents")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.top, 18)
                    .padding(.bottom, 6)
            }
            InfoLine(
                key: "DEX",
                value: "\(metadata.dexCount) file\(metadata.dexCount == 1 ? "" : "s")",
                size: size
            )
            InfoLine(key: "Permissions", value: "\(metadata.permissions.count)", size: size)
        }
    }

    private var version: String {
        switch (metadata.versionName, metadata.versionCode) {
        case let (name?, code?): return "\(name) (\(code))"
        case let (name?, nil): return name
        case let (nil, code?): return "\(code)"
        default: return "Unknown"
        }
    }

    private var requirement: String? {
        guard let min = metadata.minSdk else { return nil }
        if let name = AndroidVersion.name(for: min) {
            return "Android \(name) or later"
        }
        return "API level \(min) or later"
    }

    private var target: String? {
        guard let target = metadata.targetSdk else { return nil }
        if let name = AndroidVersion.name(for: target) {
            return "Android \(name)"
        }
        return "API level \(target)"
    }

    private var codeLine: String {
        guard !metadata.architectures.isEmpty else { return "No native libraries" }
        return metadata.architectures.joined(separator: ", ")
    }

    private var signature: String {
        guard !metadata.signingSchemes.isEmpty else { return "None found" }
        return metadata.signingSchemes.joined(separator: " + ")
    }

    private var sizeLine: String {
        ByteCountFormatter.string(fromByteCount: metadata.fileSize, countStyle: .file)
    }

    private var modified: String? {
        metadata.modified?.formatted(date: .abbreviated, time: .shortened)
    }
}

private struct InfoLine: View {
    let key: String
    let value: String
    var size: CGFloat = 13

    var body: some View {
        HStack(spacing: 4) {
            Text(key).foregroundStyle(.secondary)
            Text(value)
        }
        .font(.system(size: size))
        .lineLimit(1)
        .truncationMode(.middle)
        .padding(.vertical, 1)
        .textSelection(.enabled)
    }
}

private struct ApkTile: View {
    let metadata: ApkMetadata
    let size: CGFloat

    var body: some View {
        Image(nsImage: ApkIconRenderer.tile(for: metadata, size: size))
            .resizable()
            .interpolation(.high)
            .frame(width: size, height: size)
            .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
    }
}

private struct ApkErrorView: View {
    let message: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("APK could not be read")
                .font(.system(size: 17, weight: .semibold))
            Text(message)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: - SDK names

/// Android release names for SDK levels, only to label the card the way a
/// package installer does. Unknown levels fall back to the raw API number.
enum AndroidVersion {
    static func name(for sdk: Int) -> String? {
        switch sdk {
        case 21: return "5.0"
        case 22: return "5.1"
        case 23: return "6.0"
        case 24: return "7.0"
        case 25: return "7.1"
        case 26: return "8.0"
        case 27: return "8.1"
        case 28: return "9"
        case 29: return "10"
        case 30: return "11"
        case 31: return "12"
        case 32: return "12L"
        case 33: return "13"
        case 34: return "14"
        case 35: return "15"
        case 36: return "16"
        default: return nil
        }
    }
}
