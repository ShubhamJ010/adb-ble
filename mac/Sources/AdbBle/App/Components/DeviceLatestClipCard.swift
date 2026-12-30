import AppKit
import Observation
import SwiftUI

/// Tactile folio card for the newest clipboard item on the Device tab.
/// Pairs a subtly tilted specimen tile (with a drafting-grid + corner stamp
/// fallback when no thumbnail exists) and a calm Liquid Glass primary action.
/// Bottom padding leaves clearance for the overlapping Twin Notch below.
struct DeviceLatestClipCard: View {
    static let height: CGFloat = 82
    private static let visualWidth: CGFloat = 56
    private static let visualHeight: CGFloat = 48
    private static let visualRadius: CGFloat = 10

    let item: ClipFeedItem
    let model: AppModel

    @State private var copied = false
    @State private var saved = false
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
    }

    private var visualShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Self.visualRadius, style: .continuous)
    }

    private var linkURL: URL? {
        guard case .link(let text, _) = item else { return nil }
        return text.singleLinkURL
    }

    private var preview: LinkPreview? {
        guard let url = linkURL else { return nil }
        return model.link.linkPreview(for: url)
    }

    private var bleedColor: Color? {
        switch item {
        case .image(let image):
            return image.thumbnail?.dominantBleedColor
        case .link:
            return (preview?.thumbnail ?? preview?.image)?.dominantBleedColor
        case .text:
            return nil
        }
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            specimenTile
                .rotationEffect(.degrees(isHovered || reduceMotion ? 0 : -2))
                .scaleEffect(isHovered && !reduceMotion ? 1.03 : 1)
                .shadow(color: .black.opacity(0.30), radius: isHovered ? 8 : 5, y: isHovered ? 4 : 3)
                .animation(
                    reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.78),
                    value: isHovered
                )

            VStack(alignment: .leading, spacing: 1.5) {
                Text(item.date, format: .relative(presentation: .named))
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            actions
        }
        .padding(.horizontal, 12)
        .padding(.top, 11)
        .padding(.bottom, 21)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: Self.height, alignment: .center)
        .background(cardBackground)
        .overlay(cardBorder)
        .contentShape(shape)
        .onHover { inside in
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                isHovered = inside
            }
        }
        .task(id: linkPreviewTaskID) {
            switch item {
            case .link:
                guard let url = linkURL, model.settings.isLinkPreviewsEnabled else { return }
                model.link.ensureLinkPreview(for: url)
            case .image(let image):
                model.clipboard.ensureThumbnail(for: image)
            case .text:
                break
            }
        }
        .onTapGesture(perform: primaryAction)
        .contextMenu { contextMenuItems }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
    }

    private var linkPreviewTaskID: String {
        "\(item.id):\(model.settings.isLinkPreviewsEnabled)"
    }

    // MARK: - Specimen tile

    @ViewBuilder
    private var specimenTile: some View {
        Button {
            model.clipboard.previewClipItem(item)
        } label: {
            tileContent
                .frame(width: Self.visualWidth, height: Self.visualHeight)
                .clipShape(visualShape)
                .overlay(thumbnailBorder)
                .contentShape(visualShape)
        }
        .buttonStyle(.plain)
        .help("Quick Look")
        .accessibilityLabel("Quick Look")
    }

    @ViewBuilder
    private var tileContent: some View {
        switch item {
        case .text:
            wireframeBadge("text.alignleft")
        case .link:
            if let image = preview?.thumbnail ?? preview?.image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: Self.visualWidth, height: Self.visualHeight)
            } else {
                wireframeBadge("link")
            }
        case .image(let image):
            if let thumb = image.thumbnail {
                Image(nsImage: thumb)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: Self.visualWidth, height: Self.visualHeight)
            } else {
                wireframeBadge("photo")
            }
        }
    }

    private func wireframeBadge(_ symbol: String) -> some View {
        ZStack {
            LinearGradient(
                colors: [Color.primary.opacity(0.085), Color.primary.opacity(0.025)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            DraftingGridPattern()
                .stroke(Color.primary.opacity(0.075), lineWidth: 0.6)
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.primary.opacity(0.84))
                .offset(y: -2)
        }
        .frame(width: Self.visualWidth, height: Self.visualHeight)
    }

    private var thumbnailBorder: some View {
        visualShape.strokeBorder(
            Color.primary.opacity(isHovered ? 0.24 : 0.14),
            lineWidth: 0.8
        )
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        switch item {
        case .text(let text, _):
            Text(text)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("\(text.count) chars")
                .font(.system(size: 10.5))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
        case .link(let text, _):
            Text(linkTitle)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
            Text(linkSubtitle(fallback: text))
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .image(let image):
            Text("Image")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
            Text(imageMeta(image))
                .font(.system(size: 10.5))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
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
        GlassGroup(spacing: 6) {
            HStack(spacing: 6) {
                switch item {
                case .text(let text, _):
                    orbButton(
                        systemImage: copied ? "checkmark" : "doc.on.doc",
                        tint: copied ? .green : nil,
                        muted: !copied,
                        help: copied ? "Copied" : "Copy text"
                    ) {
                        copyText(text)
                    }
                case .link(let text, _):
                    orbButton(
                        systemImage: copied ? "checkmark" : "doc.on.doc",
                        tint: copied ? .green : bleedColor,
                        tintOpacity: copied ? 0.22 : 0.11,
                        muted: !copied,
                        help: copied ? "Copied" : "Copy link"
                    ) {
                        copyText(text)
                    }
                    if let url = linkURL {
                        orbButton(
                            systemImage: "globe",
                            tint: bleedColor,
                            tintOpacity: 0.26,
                            muted: false,
                            help: "Open link in browser"
                        ) {
                            NSWorkspace.shared.open(url)
                        }
                    }
                case .image(let image):
                    orbButton(
                        systemImage: copied ? "checkmark" : "doc.on.doc",
                        tint: copied ? .green : bleedColor,
                        tintOpacity: copied ? 0.22 : 0.11,
                        muted: !copied,
                        help: copied ? "Copied" : "Copy image"
                    ) {
                        model.clipboard.copyImageToPasteboard(image)
                        flashCopied()
                    }
                    orbButton(
                        systemImage: saved ? "checkmark" : "arrow.down.to.line",
                        tint: saved ? .green : bleedColor,
                        tintOpacity: saved ? 0.22 : 0.26,
                        muted: false,
                        help: saved ? "Saved" : "Save image to Downloads"
                    ) {
                        model.clipboard.saveImageToDownloads(image)
                        flashSaved()
                    }
                }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .layoutPriority(1)
    }

    private func orbButton(
        systemImage: String,
        tint: Color?,
        tintOpacity: Double = 0.22,
        muted: Bool,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint == .green ? Color.green : (muted ? Color.secondary : Color.primary.opacity(0.92)))
                .symbolReplaceTransition()
                .frame(width: 30, height: 30)
                .contentShape(Circle())
        }
        .buttonStyle(NotchPressButtonStyle())
        .liquidGlass(tint: tint, tintOpacity: tint == nil ? 0 : tintOpacity, interactive: true, in: Circle())
        .help(help)
        .accessibilityLabel(help)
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
            Button("Open in Preview") { model.clipboard.openImageInPreview(image) }
            Button("Save Image to Downloads") {
                model.clipboard.saveImageToDownloads(image)
                flashSaved()
            }
            Button("Copy Image") {
                model.clipboard.copyImageToPasteboard(image)
                flashCopied()
            }
        }
    }

    private func primaryAction() {
        switch item {
        case .text(let text, _), .link(let text, _):
            copyText(text)
        case .image(let image):
            model.clipboard.copyImageToPasteboard(image)
            flashCopied()
        }
    }

    private func copyText(_ text: String) {
        model.clipboard.copyHistoryItem(text)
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
        ZStack {
            shape.fill(
                LinearGradient(
                    colors: [
                        Color.primary.opacity(isHovered ? 0.08 : 0.062),
                        Color.primary.opacity(isHovered ? 0.042 : 0.028)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            if let bleed = bleedColor {
                SurfaceRadialGlow(color: bleed, isActive: true)
                    .clipShape(shape)
            }
        }
        .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: isHovered)
    }

    private var cardBorder: some View {
        shape.strokeBorder(
            bleedColor.map { $0.opacity(isHovered ? 0.34 : 0.24) }
                ?? Color.primary.opacity(isHovered ? 0.18 : 0.11),
            lineWidth: 0.85
        )
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: isHovered)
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

/// Subtle 8pt drafting-grid stroke used behind imageless specimen tiles.
private struct DraftingGridPattern: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let step: CGFloat = 8
        var x = step
        while x < rect.width {
            path.move(to: CGPoint(x: x, y: 0))
            path.addLine(to: CGPoint(x: x, y: rect.height))
            x += step
        }
        var y = step
        while y < rect.height {
            path.move(to: CGPoint(x: 0, y: y))
            path.addLine(to: CGPoint(x: rect.width, y: y))
            y += step
        }
        return path
    }
}
