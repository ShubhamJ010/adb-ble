import SwiftUI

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
        .modifier(GlassSurface(tint: tint))
    }
}

struct GlassSurface: ViewModifier {
    let tint: Color

    @ViewBuilder
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        if #available(macOS 26.0, *) {
            content
                .glassEffect(.regular.tint(tint.opacity(0.16)).interactive(), in: shape)
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .overlay(shape.strokeBorder(tint.opacity(0.22), lineWidth: 1))
                .shadow(color: .black.opacity(0.12), radius: 6, y: 3)
        }
    }
}

struct SyncFlowLane: View {
    let tint: Color
    let isLive: Bool
    let isFlashing: Bool
    let isHolding: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let live = isLive && !isHolding
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !live || reduceMotion)) { timeline in
            let elapsed = timeline.date.timeIntervalSinceReferenceDate
            ZStack {
                Capsule()
                    .fill(tint.opacity(isFlashing || isHolding ? 0.6 : 0.18))
                    .frame(height: 2)

                HStack(spacing: 6) {
                    ForEach(0..<3, id: \.self) { index in
                        let phase = isHolding
                            ? (elapsed - Double(index) * 0.45) * (.pi / 0.9)
                            : (elapsed - Double(index) * 0.15) * (.pi / 0.9)
                        let yOffset: CGFloat = (live && !reduceMotion) ? CGFloat(sin(phase)) * 2.0 : 0
                        Circle()
                            .fill(tint)
                            .frame(width: isHolding ? 3.2 : 3, height: isHolding ? 3.2 : 3)
                            .opacity(live ? 1 : isHolding ? 0.5 : 0.35)
                            .offset(y: yOffset)
                    }
                }
            }
            .frame(width: 54, height: 10)
            .scaleEffect(x: isFlashing ? 1.06 : 1, y: 1, anchor: .center)
            .animation(.easeOut(duration: 0.3), value: isFlashing || isHolding)
        }
    }
}

struct ImageClipCard: View {
    let model: AppModel

    @State private var copied = false
    @State private var saved = false
    @State private var isThumbHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)

        HStack(alignment: .center, spacing: 9) {
            if let thumb = model.phoneClipboardImageThumbnail {
                let thumbShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
                Button {
                    model.openImageInPreview()
                } label: {
                    Image(nsImage: thumb)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 44, height: 44)
                        .clipShape(thumbShape)
                        .overlay(
                            thumbShape.strokeBorder(
                                Color.primary.opacity(isThumbHovered ? 0.35 : 0.12),
                                lineWidth: 1
                            )
                        )
                        .scaleEffect(isThumbHovered ? 1.03 : 1.0)
                        .contentShape(thumbShape)
                }
                .buttonStyle(.plain)
                .onHover { isThumbHovered = $0 }
                .animation(reduceMotion ? nil : .snappy(duration: 0.22, extraBounce: 0.08), value: isThumbHovered)
                .help("Open image in Preview")
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text("Synced Image")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.primary)
                    if let size = model.phoneClipboardImageSize {
                        Text("• \(size / 1024) KB")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.secondary)
                    }
                }
                if let dim = model.phoneClipboardImageDimensions {
                    Text("\(Int(dim.width)) × \(Int(dim.height))")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 0)

            HStack(spacing: 6) {
                ClipCardIconButton(
                    systemImage: saved ? "checkmark.seal.fill" : "arrow.down.circle",
                    tint: saved ? .green : .blue,
                    help: "Save image to Downloads",
                    action: saveTapped
                )

                ClipCardIconButton(
                    systemImage: copied ? "checkmark.seal.fill" : "doc.on.doc",
                    tint: copied ? .green : Color.primary.opacity(0.8),
                    help: "Copy image to clipboard",
                    action: copyTapped
                )
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(shape.fill(Color.primary.opacity(0.045)))
        .overlay(shape.strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.8))
    }

    private func saveTapped() {
        model.saveImageToDownloads()
        withAnimation(.snappy(duration: 0.25)) { saved = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            withAnimation(.snappy(duration: 0.25)) { saved = false }
        }
    }

    private func copyTapped() {
        model.copySyncedImageToPasteboard()
        withAnimation(.snappy(duration: 0.25)) { copied = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            withAnimation(.snappy(duration: 0.25)) { copied = false }
        }
    }
}

struct ClipCardIconButton: View {
    let systemImage: String
    let tint: Color
    let help: String
    let action: () -> Void

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)

        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 26, height: 26)
                .background(
                    tint.opacity(isHovered ? 0.2 : 0.12),
                    in: shape
                )
                .overlay(shape.strokeBorder(tint.opacity(isHovered ? 0.4 : 0.22), lineWidth: 1))
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .scaleEffect(isHovered && !reduceMotion ? 1.06 : 1)
        .onHover { isHovered = $0 }
        .animation(reduceMotion ? nil : .snappy(duration: 0.2, extraBounce: 0.06), value: isHovered)
        .help(help)
    }
}

struct ClipEntryCard: View {
    let entry: ClipEntry
    let isTop: Bool
    let onCopy: () -> Void

    @State private var copied = false
    /// Only the newest card previews on hover: it releases its clamp so the whole
    /// clip is readable. History rows keep their compact two-line shape.
    @State private var isPreviewing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// One spring drives the grow, the fill and the border so they stay in step.
    private var previewAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.84)
    }

    @ViewBuilder
    var body: some View {
        if isTop {
            cardBody
                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .onTapGesture(perform: onCopy)
        } else {
            cardBody
        }
    }

    private var cardBody: some View {
        HStack(alignment: .top, spacing: 8) {
            if !isTop {
                Text("\(entry.index)")
                    .font(.system(size: 9, weight: .bold, design: .rounded))
                    .foregroundStyle(.secondary)
                    .frame(width: 17, height: 17)
                    .background(Circle().fill(Color.primary.opacity(0.07)))
            }

            if linkURL != nil {
                VStack(alignment: .leading, spacing: 2) {
                    Text(linkTitle)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(isPreviewing ? 2 : 1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(entry.text)
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .lineLimit(isPreviewing ? nil : 1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text(entry.text)
                    .font(.system(size: 11, design: .monospaced))
                    .lineLimit(isPreviewing ? nil : 2)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.leading)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, isTop ? 1 : 0)
            }

            Spacer(minLength: 0)

            // Every card carries the same 26pt action slots: Safari for links,
            // copy for everything.
            HStack(spacing: 6) {
                if let url = linkURL {
                    ClipCardIconButton(
                        systemImage: "safari",
                        tint: .blue,
                        help: "Open link in Safari"
                    ) {
                        NSWorkspace.shared.open(url)
                    }
                }

                ClipCardIconButton(
                    systemImage: copied ? "checkmark.seal.fill" : "doc.on.doc",
                    tint: copied ? .green : Color.primary.opacity(0.8),
                    help: "Copy to clipboard",
                    action: copyTapped
                )
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground)
        .overlay(cardBorder)
        .shadow(
            color: isTop ? Color.white.opacity(0.28) : .clear,
            radius: isTop ? 12 : 0,
            y: isTop ? 3 : 0
        )
        .onHover { isPreviewing = isTop && $0 }
        .animation(previewAnimation, value: isPreviewing)
    }

    // MARK: Link cards

    /// History entries that are plain http(s) URLs render as link cards.
    private var linkURL: URL? { entry.text.singleLinkURL }

    /// Title parsed from the link: the humanised last path segment, else the site name.
    private var linkTitle: String {
        guard let url = linkURL else { return entry.text }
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

    private func copyTapped() {
        onCopy()
        withAnimation(.snappy(duration: 0.25)) { copied = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            withAnimation(.snappy(duration: 0.25)) { copied = false }
        }
    }

    /// The newest entry floats above the rest: plain surface lifted by a soft white
    /// glow and drop shadow, no colour gradient.
    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(
                isTop
                    ? AnyShapeStyle(Color.white.opacity(isPreviewing ? 0.15 : 0.10))
                    : AnyShapeStyle(Color.primary.opacity(isPreviewing ? 0.08 : 0.045))
            )
    }

    private var cardBorder: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(
                isTop
                    ? AnyShapeStyle(Color.white.opacity(isPreviewing ? 0.72 : 0.5))
                    : AnyShapeStyle(Color.primary.opacity(isPreviewing ? 0.22 : 0.05)),
                lineWidth: isTop ? 1.2 : 0.8
            )
    }
}
