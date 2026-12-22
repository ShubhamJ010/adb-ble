import AppKit
import Observation
import SwiftUI

/// Compact single-clip card for the Device tab. Every clip type shares the same
/// fixed card height, 48pt leading visual, aligned text column, and centered
/// trailing action so switching clips never shifts the layout or resizes the tab.
struct DeviceLatestClipCard: View {
    static let height: CGFloat = 72
    private static let visualSide: CGFloat = 48
    private static let visualRadius: CGFloat = 12

    let item: ClipFeedItem
    let model: AppModel

    @State private var copied = false
    @State private var saved = false
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
    }

    private var visualShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Self.visualRadius, style: .continuous)
    }

    private var accent: Color {
        switch item {
        case .text: return .teal
        case .link: return .blue
        case .image: return .indigo
        }
    }

    private var linkURL: URL? {
        guard case .link(let text, _) = item else { return nil }
        return text.singleLinkURL
    }

    private var preview: LinkPreview? {
        guard let url = linkURL else { return nil }
        return model.linkPreview(for: url)
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            leadingVisual
                .frame(width: Self.visualSide, height: Self.visualSide)

            VStack(alignment: .leading, spacing: 2) {
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            actions
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: Self.height, alignment: .center)
        .background(cardBackground)
        .overlay(cardBorder)
        .contentShape(shape)
        .onHover { inside in
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                isHovered = inside
            }
        }
        .task(id: linkPreviewTaskID) {
            guard let url = linkURL, model.isLinkPreviewsEnabled else { return }
            model.ensureLinkPreview(for: url)
        }
        .onTapGesture(perform: primaryAction)
        .contextMenu { contextMenuItems }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
    }

    private var linkPreviewTaskID: String {
        "\(item.id):\(model.isLinkPreviewsEnabled)"
    }

    // MARK: - Leading visual

    @ViewBuilder
    private var leadingVisual: some View {
        switch item {
        case .text:
            badge("text.alignleft", tint: accent)
        case .link:
            if let image = preview?.thumbnail ?? preview?.image {
                ZStack(alignment: .bottomTrailing) {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: Self.visualSide, height: Self.visualSide)
                        .clipShape(visualShape)
                        .overlay(thumbnailBorder)

                    if let icon = preview?.icon {
                        Image(nsImage: icon)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 14, height: 14)
                            .padding(2)
                            .background(
                                Color(nsColor: .windowBackgroundColor).opacity(0.94),
                                in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                            )
                            .offset(x: 3, y: 3)
                    }
                }
                .frame(width: Self.visualSide, height: Self.visualSide)
            } else {
                badge("link", tint: accent)
            }
        case .image(let image):
            if let thumb = image.thumbnail {
                Button {
                    model.openImageInPreview(image)
                } label: {
                    Image(nsImage: thumb)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: Self.visualSide, height: Self.visualSide)
                        .clipShape(visualShape)
                        .overlay(thumbnailBorder)
                        .contentShape(visualShape)
                }
                .buttonStyle(.plain)
                .help("Open image in Preview")
                .accessibilityLabel("Open image in Preview")
            } else {
                badge("photo", tint: accent)
            }
        }
    }

    private func badge(_ symbol: String, tint: Color) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: Self.visualSide, height: Self.visualSide)
            .background(tint.opacity(0.14), in: visualShape)
            .overlay(
                visualShape.strokeBorder(tint.opacity(0.22), lineWidth: 0.8)
            )
    }

    private var thumbnailBorder: some View {
        visualShape.strokeBorder(
            Color.primary.opacity(isHovered ? 0.24 : 0.12),
            lineWidth: 0.8
        )
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        switch item {
        case .text(let text, _):
            Text(text)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(3)
                .truncationMode(.tail)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .link(let text, _):
            VStack(alignment: .leading, spacing: 2) {
                Text(linkTitle)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.leading)

                Text(linkSubtitle(fallback: text))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        case .image(let image):
            VStack(alignment: .leading, spacing: 2) {
                Text("Image")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)

                Text(imageMeta(image))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }

    private var linkTitle: String {
        if let title = preview?.title?.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty {
            return title
        }
        guard let url = linkURL else { return item.text ?? "" }
        return url.host.map { $0.replacingOccurrences(of: "www.", with: "") } ?? (item.text ?? "")
    }

    private func linkSubtitle(fallback: String) -> String {
        guard let url = linkURL else { return fallback }
        let host = (url.host ?? "").replacingOccurrences(of: "www.", with: "")
        let path = url.path == "/" ? "" : url.path
        let address = path.isEmpty ? host : "\(host)\(path)"
        return address.isEmpty ? fallback : address
    }

    private func imageMeta(_ image: ClipFeedImage) -> String {
        var parts: [String] = []
        if let dim = image.dimensions {
            parts.append("\(Int(dim.width)) × \(Int(dim.height))")
        }
        parts.append(ByteCountFormatter.string(fromByteCount: Int64(image.byteCount), countStyle: .file))
        return parts.joined(separator: " · ")
    }

    // MARK: - Actions

    @ViewBuilder
    private var actions: some View {
        switch item {
        case .text(let text, _):
            ClipCardIconButton(
                systemImage: copied ? "checkmark" : "doc.on.doc",
                tint: copied ? .green : .teal,
                help: copied ? "Copied" : "Copy text"
            ) {
                copyText(text)
            }
            .accessibilityLabel(copied ? "Copied" : "Copy text")
        case .link:
            if let url = linkURL {
                ClipCardIconButton(
                    systemImage: "globe",
                    tint: .blue,
                    help: "Open link in browser"
                ) {
                    NSWorkspace.shared.open(url)
                }
                .accessibilityLabel("Open link in browser")
            }
        case .image(let image):
            ClipCardIconButton(
                systemImage: saved ? "checkmark.seal.fill" : "arrow.down.circle",
                tint: saved ? .green : .blue,
                help: "Save image to Downloads"
            ) {
                model.saveImageToDownloads(image)
                flashSaved()
            }
            .accessibilityLabel("Save image to Downloads")
        }
    }

    @ViewBuilder
    private var contextMenuItems: some View {
        switch item {
        case .text(let text, _):
            Button("Copy Text") { copyText(text) }
        case .link(let text, _):
            if let url = linkURL {
                Button("Open Link") { NSWorkspace.shared.open(url) }
            }
            Button("Copy Link") { copyText(text) }
        case .image(let image):
            Button("Open in Preview") { model.openImageInPreview(image) }
            Button("Save Image to Downloads") {
                model.saveImageToDownloads(image)
                flashSaved()
            }
            Button("Copy Image") {
                model.copyImageToPasteboard(image)
                flashCopied()
            }
        }
    }

    private func primaryAction() {
        switch item {
        case .text(let text, _), .link(let text, _):
            copyText(text)
        case .image(let image):
            model.copyImageToPasteboard(image)
            flashCopied()
        }
    }

    private func copyText(_ text: String) {
        model.copyHistoryItem(text)
        flashCopied()
    }

    private func flashCopied() {
        withAnimation(.snappy(duration: 0.25)) { copied = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            withAnimation(.snappy(duration: 0.25)) { copied = false }
        }
    }

    private func flashSaved() {
        withAnimation(.snappy(duration: 0.25)) { saved = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            withAnimation(.snappy(duration: 0.25)) { saved = false }
        }
    }

    // MARK: - Surface

    private var cardBackground: some View {
        shape.fill(
            LinearGradient(
                colors: [
                    Color.primary.opacity(isHovered ? 0.08 : 0.05),
                    Color.primary.opacity(isHovered ? 0.05 : 0.03)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        )
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isHovered)
    }

    private var cardBorder: some View {
        shape.strokeBorder(
            Color.primary.opacity(isHovered ? 0.16 : 0.08),
            lineWidth: 0.8
        )
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isHovered)
    }

    private var accessibilityText: String {
        switch item {
        case .text(let text, _):
            return "Copied text: \(text)"
        case .link:
            return "Copied link: \(linkTitle). \(linkSubtitle(fallback: ""))"
        case .image(let image):
            return "Copied image, \(imageMeta(image))"
        }
    }
}
