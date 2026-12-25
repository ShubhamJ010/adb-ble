import AppKit
import SwiftUI

/// Liquid Glass Twin-Notch pill beneath the newest clip card.
/// Shows the icon-only Mac—Phone bridge when Smart Auto Sync is on (plus a
/// compact Pull button when Shizuku is unavailable), or the compact Pull / Push
/// capsule when off. Zero status words — tooltips and VoiceOver carry details.
struct ClipStatusCard: View {
    let model: AppModel
    var glassNamespace: Namespace.ID?

    @State private var flash = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isHolding: Bool {
        model.isClipScreenGateEnabled && model.isGattConnected && !model.isPhoneScreenOn
    }

    private var showManualPullInAutoSync: Bool {
        model.phonePermissions["shizuku"] == false
    }

    private var shizukuClipboardHelp: String {
        if model.phonePermissions["overlay"] == true {
            return "Without Shizuku, background clipboard watching is unavailable. Manual Pull and Push use the phone's focus fallback, so keep the phone unlocked. Quick Tile, Share, and screenshot sync can still work."
        }
        return "Without Shizuku, background clipboard watching is unavailable. Enable Display over other apps for manual Pull and Push fallback; otherwise Pull uses cached history and Push may not apply. Quick Tile, Share, and screenshot sync can still work."
    }

    private var bridgeHelp: String {
        if showManualPullInAutoSync { return shizukuClipboardHelp }
        if isHolding {
            return "Turn on your phone screen to send clipboard items from Mac to phone, or turn off “Copy Only When Screen On” in Settings → Clipboard Sync."
        }
        switch model.smartLinkPhase {
        case .connected: return "Clipboard synced live"
        case .reconnecting: return "Reconnecting clipboard sync"
        case .sleeping, .off: return "Clipboard sync paused"
        }
    }

    private var tint: Color {
        if showManualPullInAutoSync { return .red }
        if isHolding { return .orange }
        guard model.isSmartAutoSync else { return .secondary }
        switch model.smartLinkPhase {
        case .connected:    return .green
        case .reconnecting: return .orange
        case .sleeping, .off: return .secondary
        }
    }

    var body: some View {
        let content = Group {
            if model.isSmartAutoSync {
                autoSyncNotch
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .center)))
            } else {
                manualNotch
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .center)))
            }
        }
        .frame(height: DeviceClipboardCard.notchHeight)
        .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86), value: model.isSmartAutoSync)
        .onChange(of: model.clipFeed.first?.id) { _, _ in
            guard !reduceMotion else { return }
            withAnimation(.easeOut(duration: 0.18)) { flash = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
                withAnimation(.easeOut(duration: 0.35)) { flash = false }
            }
        }

        if let glassNamespace {
            content.liquidGlassID("clipNotch", in: glassNamespace)
        } else {
            content
        }
    }

    private var autoSyncNotch: some View {
        HStack(spacing: 7) {
            Image(systemName: "laptopcomputer")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.secondary)

            SyncFlowLane(
                tint: isHolding ? Color.orange : tint,
                isLive: !isHolding && !showManualPullInAutoSync && model.isGattConnected,
                isFlashing: flash,
                isHolding: isHolding
            )
            .frame(width: 48)

            Image(systemName: "iphone.gen3")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isHolding ? Color.orange : tint)
                .symbolReplaceTransition()

            if showManualPullInAutoSync {
                Button {
                    model.pullClipboard()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.down.to.line")
                            .font(.system(size: 9.5, weight: .bold))
                        Text("Pull")
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .foregroundStyle(Color.red.opacity(0.95))
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                    .background(Color.red.opacity(0.18), in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(NotchPressButtonStyle())
                .disabled(!model.bluetoothOK || model.isClipOperating)
                .opacity(model.bluetoothOK && !model.isClipOperating ? 1 : 0.45)
                .help("Pull the newest phone clipboard to this Mac")
                .accessibilityLabel("Pull phone clipboard")
            }
        }
        .padding(.leading, 13)
        .padding(.trailing, showManualPullInAutoSync ? 5 : 13)
        .frame(height: DeviceClipboardCard.notchHeight)
        .liquidGlass(in: Capsule())
        .help(bridgeHelp)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(bridgeHelp)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: showManualPullInAutoSync)
    }

    private var manualNotch: some View {
        HStack(spacing: 3) {
            notchActionButton(
                title: "Pull",
                systemImage: "arrow.down.to.line",
                help: "Pull the newest phone clipboard to this Mac"
            ) {
                model.pullClipboard()
            }

            notchActionButton(
                title: "Push",
                systemImage: "arrow.up.to.line",
                help: "Push this Mac's clipboard to the phone"
            ) {
                model.pushClipboard()
            }
        }
        .padding(.horizontal, 4)
        .frame(height: DeviceClipboardCard.notchHeight)
        .liquidGlass(in: Capsule())
        .disabled(!model.bluetoothOK || model.isClipOperating)
        .opacity(model.bluetoothOK ? 1 : 0.5)
        .animation(.easeInOut(duration: 0.2), value: model.bluetoothOK)
    }

    private func notchActionButton(
        title: String,
        systemImage: String,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4.5) {
                Image(systemName: systemImage)
                    .font(.system(size: 10.5, weight: .bold))
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(.primary.opacity(0.92))
            .padding(.horizontal, 11)
            .frame(height: 24)
            .background(Color.primary.opacity(0.10), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(NotchPressButtonStyle())
        .help(help)
        .accessibilityLabel(title)
    }
}

struct ClipGlassButton: View {
    let systemImage: String
    let subtext: String
    let tint: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: systemImage)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(tint)
                    .shadow(color: tint.opacity(0.35), radius: 4)
                Text(subtext)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 52)
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .liquidGlass(
            tint: tint,
            tintOpacity: 0.16,
            interactive: true,
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
    }
}

/// One card in the unified clipboard feed. Text, links, and images share the
/// same surface; only the leading glyph and the actions change.
struct ClipFeedCard: View {
    let item: ClipFeedItem
    let isNewest: Bool
    let model: AppModel

    @State private var copied = false
    @State private var saved = false
    @State private var isHovered = false
    @State private var isExpanded = false
    @State private var hoverWork: DispatchWorkItem?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
    }

    private var sourceLabel: String {
        switch item {
        case .text: return "TEXT"
        case .link: return "LINK"
        case .image: return "IMAGE"
        }
    }

    var body: some View {
        let preview = linkPreview
        let heroBanner = heroImage(from: preview)

        Group {
            if case .link(let text, _) = item, let url = text.singleLinkURL, let heroBanner {
                heroLinkBody(url: url, preview: preview, banner: heroBanner)
            } else {
                standardBody(preview: preview)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground)
        .overlay(cardBorder)
        .contentShape(shape)
        .onHover(perform: handleHover)
        .onDisappear {
            hoverWork?.cancel()
            hoverWork = nil
        }
        .task(id: linkPreviewTaskID) {
            guard case .link(let text, _) = item,
                  model.isLinkPreviewsEnabled,
                  let url = text.singleLinkURL
            else { return }
            model.ensureLinkPreview(for: url)
        }
        .onTapGesture(perform: primaryAction)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText(preview: preview))
    }

    private var linkPreviewTaskID: String {
        "\(item.id):\(model.isLinkPreviewsEnabled)"
    }

    private func standardBody(preview: LinkPreview?) -> some View {
        HStack(alignment: .top, spacing: 9) {
            leading(preview: preview)

            VStack(alignment: .leading, spacing: 3) {
                header
                content(preview: preview)
            }

            Spacer(minLength: 0)

            actions
        }
    }

    private func heroLinkBody(url: URL, preview: LinkPreview?, banner: NSImage) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .center, spacing: 7) {
                linkIconBadge(preview: preview, size: 20)
                header
                Spacer(minLength: 0)
                actions
            }

            Button {
                NSWorkspace.shared.open(url)
            } label: {
                heroBannerView(banner)
                    .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .buttonStyle(.plain)
            .help("Open \(url.host ?? "link") in browser")

            VStack(alignment: .leading, spacing: 2) {
                Text(resolvedLinkTitle(preview: preview))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                if let desc = preview?.description, !desc.isEmpty {
                    Text(desc)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Text(linkSubtitle(url: url, preview: preview))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: Leading glyph / thumbnail

    @ViewBuilder
    private func leading(preview: LinkPreview?) -> some View {
        switch item {
        case .image:
            imageThumbnail
        case .link:
            if let thumb = preview?.thumbnail ?? preview?.image {
                linkThumbnail(thumb, icon: preview?.icon)
            } else {
                linkIconBadge(preview: preview, size: 28)
            }
        case .text:
            glyph("text.alignleft", tint: .teal)
        }
    }

    @ViewBuilder
    private func heroBannerView(_ banner: NSImage) -> some View {
        let ratio = banner.size.width / max(banner.size.height, 1)
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        if ratio >= 1.25 {
            Image(nsImage: banner)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(maxWidth: .infinity)
                .frame(height: heroBannerHeight(for: banner))
                .clipShape(shape)
                .overlay(
                    shape.strokeBorder(Color.primary.opacity(isHovered ? 0.28 : 0.14), lineWidth: 0.8)
                )
        } else {
            Image(nsImage: banner)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: .infinity)
                .frame(height: 136)
                .background(Color.black.opacity(0.28))
                .clipShape(shape)
                .overlay(
                    shape.strokeBorder(Color.primary.opacity(isHovered ? 0.28 : 0.14), lineWidth: 0.8)
                )
        }
    }

    private func linkThumbnail(_ image: NSImage, icon: NSImage?) -> some View {
        let ratio = image.size.width / max(image.size.height, 1)
        let thumbShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return ZStack(alignment: .bottomTrailing) {
            Group {
                if ratio >= 1.15 {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 72, height: 48)
                        .background(Color.black.opacity(0.26))
                }
            }
            .frame(width: 72, height: 48)
            .clipShape(thumbShape)
            .overlay(
                thumbShape.strokeBorder(Color.primary.opacity(isHovered ? 0.34 : 0.20), lineWidth: 0.9)
            )

            if let icon {
                Image(nsImage: icon)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 13, height: 13)
                    .padding(1.5)
                    .background(
                        Color(nsColor: .windowBackgroundColor).opacity(0.92),
                        in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.22), lineWidth: 0.5)
                    )
                    .offset(x: 3, y: 3)
            }
        }
    }

    @ViewBuilder
    private func linkIconBadge(preview: LinkPreview?, size: CGFloat) -> some View {
        if let icon = preview?.icon {
            Image(nsImage: icon)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: size * 0.68, height: size * 0.68)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.16, style: .continuous))
                .frame(width: size, height: size)
                .background(
                    Color.primary.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                )
        } else {
            Image(systemName: "link")
                .font(.system(size: size * 0.44, weight: .semibold))
                .foregroundStyle(Color.blue)
                .frame(width: size, height: size)
                .background(
                    Color.blue.opacity(0.14),
                    in: RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                )
        }
    }

    @ViewBuilder
    private var imageThumbnail: some View {
        if let image = item.imageCard {
            if let thumb = image.thumbnail {
                Button {
                    model.openImageInPreview(image)
                } label: {
                    Image(nsImage: thumb)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 44, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.primary.opacity(isHovered ? 0.38 : 0.24), lineWidth: 1)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("Open image in Preview")
            } else {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
                    .frame(width: 44, height: 44)
                    .overlay(
                        Image(systemName: "photo")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(.tertiary)
                    )
            }
        }
    }

    private func glyph(_ name: String, tint: Color) -> some View {
        Image(systemName: name)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 28, height: 28)
            .background(
                tint.opacity(0.14),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
    }

    // MARK: Header / content

    private var header: some View {
        HStack(spacing: 5) {
            Text(sourceLabel)
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .tracking(0.45)
                .foregroundStyle(isNewest ? AnyShapeStyle(Color.white.opacity(0.96)) : AnyShapeStyle(.white.opacity(0.86)))

            Text("·")
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(.white.opacity(0.58))

            Text(item.date, format: .relative(presentation: .named))
                .font(.system(size: 9, weight: .regular))
                .foregroundStyle(.white.opacity(0.5))

            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private func content(preview: LinkPreview?) -> some View {
        switch item {
        case .link(let text, _):
            VStack(alignment: .leading, spacing: 1) {
                ExpandableClipText(
                    text: resolvedLinkTitle(preview: preview),
                    font: .system(size: 11.5, weight: .semibold),
                    collapsedLines: 1,
                    expandedLines: 2,
                    isExpanded: isExpanded
                )

                Text(text.singleLinkURL.map { linkSubtitle(url: $0, preview: preview) } ?? text)
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        case .text(let text, _):
            ExpandableClipText(
                text: text,
                font: .system(size: 11, design: .monospaced),
                collapsedLines: 2,
                expandedLines: 8,
                isExpanded: isExpanded
            )
        case .image:
            VStack(alignment: .leading, spacing: 1) {
                Text("Image")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.primary)

                Text(imageMeta)
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private var imageMeta: String {
        guard let image = item.imageCard else { return "" }
        var parts: [String] = []
        if let dim = image.dimensions {
            parts.append("\(Int(dim.width)) × \(Int(dim.height))")
        }
        parts.append(
            ByteCountFormatter.string(fromByteCount: Int64(image.byteCount), countStyle: .file)
        )
        return parts.joined(separator: " · ")
    }

    // MARK: Actions

    @ViewBuilder
    private var actions: some View {
        let hasButtons = !isNewest || !isPlainText
        if hasButtons {
            GlassGroup(spacing: 6) {
                HStack(spacing: 6) {
                    switch item {
                    case .link(let text, _):
                        if let url = text.singleLinkURL {
                            ClipCardIconButton(
                                systemImage: "globe",
                                tint: .blue,
                                help: "Open link in Safari"
                            ) {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        if !isNewest {
                            copyButton
                        }
                    case .text:
                        if !isNewest {
                            copyButton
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
                        if !isNewest {
                            ClipCardIconButton(
                                systemImage: copied ? "checkmark.seal.fill" : "doc.on.doc",
                                tint: copied ? .green : Color.primary.opacity(0.8),
                                help: "Copy image to clipboard"
                            ) {
                                model.copyImageToPasteboard(image)
                                flashCopied()
                            }
                        }
                    }
                }
            }
            .opacity(isHovered || isNewest ? 1 : 0.72)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isHovered)
        }
    }

    private var copyButton: some View {
        ClipCardIconButton(
            systemImage: copied ? "checkmark.seal.fill" : "doc.on.doc",
            tint: copied ? .green : Color.primary.opacity(0.8),
            help: "Copy to clipboard"
        ) {
            copyTapped()
        }
    }

    // MARK: Actions & styling

    private func handleHover(_ inside: Bool) {
        hoverWork?.cancel()
        hoverWork = nil

        if reduceMotion {
            isHovered = inside
            isExpanded = inside
            return
        }

        withAnimation(.easeOut(duration: 0.14)) {
            isHovered = inside
        }

        let work = DispatchWorkItem {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.88)) {
                isExpanded = inside
            }
        }
        hoverWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + (inside ? 0.14 : 0.06),
            execute: work
        )
    }

    /// Text cards only copy; the newest one already is the clipboard.
    private var isPlainText: Bool {
        if case .text = item { return true }
        return false
    }

    private func primaryAction() {
        switch item {
        case .text, .link:
            copyTapped()
        case .image(let image):
            model.copyImageToPasteboard(image)
            flashCopied()
        }
    }

    private func copyTapped() {
        guard let text = item.text else { return }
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

    private var cardBackground: some View {
        shape.fill(
            isNewest
                ? Color.white.opacity(isHovered ? 0.13 : 0.09)
                : Color.primary.opacity(isHovered ? 0.075 : 0.045)
        )
        .shadow(
            color: isNewest ? Color.white.opacity(0.22) : .clear,
            radius: isNewest ? 10 : 0,
            y: isNewest ? 2 : 0
        )
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isHovered)
    }

    private var cardBorder: some View {
        shape.strokeBorder(
            isNewest
                ? Color.white.opacity(isHovered ? 0.52 : 0.34)
                : Color.primary.opacity(isHovered ? 0.16 : 0.06),
            lineWidth: isNewest ? 1.1 : 0.8
        )
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isHovered)
    }

    // MARK: Link helpers

    private var linkPreview: LinkPreview? {
        guard case .link(let text, _) = item, let url = text.singleLinkURL else { return nil }
        return model.linkPreview(for: url)
    }

    private func heroImage(from preview: LinkPreview?) -> NSImage? {
        guard isNewest, let img = preview?.image else { return nil }
        return img
    }

    private func heroBannerHeight(for image: NSImage) -> CGFloat {
        // Card inner width is 312pt (360pt popover - 28pt outer - 20pt card padding).
        let natural = 312 * (image.size.height / max(image.size.width, 1))
        return min(164, max(108, natural))
    }

    private func resolvedLinkTitle(preview: LinkPreview?) -> String {
        if let title = preview?.title, !title.isEmpty {
            return title
        }
        return linkTitle
    }

    private func linkSubtitle(url: URL, preview: LinkPreview?) -> String {
        let cleanHost = (url.host ?? "").replacingOccurrences(of: "www.", with: "")
        let path = url.path == "/" ? "" : url.path
        let urlLabel = cleanHost + path
        if let site = preview?.siteName, !site.isEmpty,
           site.caseInsensitiveCompare(cleanHost) != .orderedSame {
            return "\(site) · \(urlLabel)"
        }
        return urlLabel.isEmpty ? (item.text ?? "") : urlLabel
    }

    private var linkTitle: String {
        guard let url = item.text?.singleLinkURL else { return item.text ?? "" }
        let host = (url.host ?? "").replacingOccurrences(of: "www.", with: "")
        let site = host.split(separator: ".").first.map(String.init) ?? host

        let segments = url.path.split(separator: "/").map(String.init)
        if let slug = segments.last(where: { segment in
            let decoded = segment.removingPercentEncoding ?? segment
            return !decoded.isEmpty && !decoded.allSatisfy(\.isNumber)
        }) {
            let decoded = slug.removingPercentEncoding ?? slug
            let words = decoded
                .replacingOccurrences(of: "-", with: " ")
                .replacingOccurrences(of: "_", with: " ")
                .trimmingCharacters(in: .whitespaces)
            if words.count > 1, words.count < 60 {
                return words.capitalized
            }
        }
        return site.capitalized
    }

    private func accessibilityText(preview: LinkPreview?) -> String {
        switch item {
        case .text(let text, _):
            return "Copied text: \(text)"
        case .link(let text, _):
            if let title = preview?.title, !title.isEmpty {
                return "Shared link: \(title), \(text)"
            }
            return "Shared link: \(text)"
        case .image:
            return "Synced image, \(imageMeta)"
        }
    }
}

/// Smoothly reveals truncated text from `collapsedLines` to `expandedLines`
/// by interpolating the clipped height while keeping both `Text` layouts fixed,
/// avoiding glyph crossfade ghosting and abrupt height snaps inside the feed.
