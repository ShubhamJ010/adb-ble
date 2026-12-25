import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// Geometry shared by the SwiftUI view and the panel controller so the window
/// always fits the two floating glass surfaces (search capsule + result card).
enum SpotlightClipLayout {
    static let contentWidth: CGFloat = 512
    static let horizontalBleed: CGFloat = 44
    static let topBleed: CGFloat = 36
    static let bottomBleed: CGFloat = 44
    static let headerHeight: CGFloat = 86
    static let headerGap: CGFloat = 10
    static let maxBodyHeight: CGFloat = 500
    static let emptyBodyHeight: CGFloat = 160
    static let rowHeight: CGFloat = 62
    static var minBodyHeight: CGFloat { rowHeight + bodyPadding * 2 }
    static let bodyPadding: CGFloat = 10
    static let bodyCornerRadius: CGFloat = 36

    // Staggered mirror choreography using native Liquid Glass `.materialize`:
    // Open:  header materializes first -> body materializes 60ms later.
    // Close: body dematerializes first -> header dematerializes 50ms later.
    static let headerOpenDuration: TimeInterval = 0.24
    static let headerCloseDuration: TimeInterval = 0.18
    static let bodyOpenDelay: TimeInterval = 0.06
    static let bodyOpenDuration: TimeInterval = 0.30
    static let bodyCloseDuration: TimeInterval = 0.20
    static let headerCloseDelay: TimeInterval = 0.05
    static let totalCloseDuration: TimeInterval = headerCloseDelay + headerCloseDuration + 0.04
    static let resizeDuration: TimeInterval = 0.24
    static let openCurve: (Double, Double, Double, Double) = (0.16, 1.0, 0.30, 1.0)
    static let closeCurve: (Double, Double, Double, Double) = (0.40, 0.0, 0.85, 1.0)

    static var canvasWidth: CGFloat { contentWidth + horizontalBleed * 2 }

    static func bodyHeight(itemCount: Int) -> CGFloat {
        guard itemCount > 0 else { return emptyBodyHeight }
        let rows = CGFloat(itemCount) * rowHeight + bodyPadding * 2
        return min(maxBodyHeight, max(minBodyHeight, rows))
    }

    static func canvasHeight(itemCount: Int) -> CGFloat {
        topBleed + headerHeight + headerGap + bodyHeight(itemCount: itemCount) + bottomBleed
    }

    static var maxCanvasHeight: CGFloat {
        topBleed + headerHeight + headerGap + maxBodyHeight + bottomBleed
    }
}

/// Shared, observable panel state: the controller resets/reads it on the
/// hotkey and key events; the view binds the search field and selection to it.
@Observable
final class SpotlightClipboardState {
    var query = ""
    var selectedIndex = 0
    /// Highlight only appears once arrow keys move the selection, so a fresh
    /// panel matches the clean Spotlight list in the reference.
    var isKeyboardSelected = false
    var copiedID: String?
    var savedID: String?
    var focusToken = 0
    var isHeaderPresented = false
    var isBodyPresented = false

    var isPresented: Bool {
        get { isHeaderPresented || isBodyPresented }
        set {
            isHeaderPresented = newValue
            isBodyPresented = newValue
        }
    }

    func reset() {
        query = ""
        selectedIndex = 0
        isKeyboardSelected = false
        copiedID = nil
        savedID = nil
        focusToken += 1
    }
}

/// Presents one clipboard feed entry with macOS HIG concentric spacing:
/// text, rich link (title/thumbnail/favicon/"Link" subtitle), or image.
struct SpotlightClipRowModel {
    static let plainTextIcon: NSImage = NSWorkspace.shared.icon(for: .plainText)

    let item: ClipFeedItem
    let title: String
    let subtitle: String
    let symbolName: String
    let thumbnail: NSImage?
    let favicon: NSImage?
    let linkURL: URL?

    init(item: ClipFeedItem, preview: LinkPreview? = nil) {
        self.item = item
        switch item {
        case .text(let text, let date), .link(let text, let date):
            let url = text.singleLinkURL
            self.linkURL = url
            if url != nil {
                let previewTitle = preview?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
                self.title = (previewTitle?.isEmpty == false) ? previewTitle! : Self.flatTitle(text)
                self.subtitle = "Link · \(Self.copied(date))"
                self.symbolName = "link"
                self.thumbnail = preview?.thumbnail ?? preview?.image
                self.favicon = preview?.icon
            } else {
                self.title = Self.flatTitle(text)
                self.subtitle = "Text · \(Self.copied(date))"
                self.symbolName = "doc.text.fill"
                self.thumbnail = nil
                self.favicon = nil
            }
        case .image(let image):
            self.title = Self.imageTitle(image)
            self.subtitle = "\(Self.imageKind(image)) · \(Self.copied(image.date))"
            self.symbolName = "photo"
            self.thumbnail = image.thumbnail
            self.favicon = nil
            self.linkURL = nil
        }
    }

    static func flatTitle(_ text: String) -> String {
        let collapsed = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return collapsed.isEmpty ? "(whitespace)" : collapsed
    }

    static func imageTitle(_ image: ClipFeedImage) -> String {
        if let display = image.displayName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !display.isEmpty {
            if display.lowercased().hasPrefix("screenshot_") { return "Screenshot" }
            let stem = (display as NSString).deletingPathExtension
            if !ClipImagePath.isValidSHA(stem), !display.hasPrefix("synced_clip_") {
                return display
            }
        }
        let name = image.fileURL.lastPathComponent
        let stem = image.fileURL.deletingPathExtension().lastPathComponent
        if !name.isEmpty, !name.hasPrefix("synced_clip_"), !ClipImagePath.isValidSHA(stem) {
            return name
        }
        return dateTitle(image.date)
    }

    static func imageKind(_ image: ClipFeedImage) -> String {
        switch image.fileURL.pathExtension.lowercased() {
        case "png": return "PNG image"
        case "jpg", "jpeg": return "JPEG image"
        case "webp": return "WebP image"
        default: return "Image"
        }
    }

    static func time(_ date: Date) -> String {
        timeFormatter.string(from: date)
    }

    /// "Copied 12:18 AM" today, "Copied yesterday" the day before, then a date.
    static func copied(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return "Copied \(time(date))"
        }
        if Calendar.current.isDateInYesterday(date) {
            return "Copied yesterday"
        }
        return "Copied \(dayFormatter.string(from: date))"
    }

    static func dateTitle(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return "Today, \(time(date))"
        }
        if Calendar.current.isDateInYesterday(date) {
            return "Yesterday, \(time(date))"
        }
        return "\(dayFormatter.string(from: date)), \(time(date))"
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "h:mm a"
        return formatter
    }()

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d"
        return formatter
    }()
}

/// Typing in the search capsule filters the feed by text, title or subtitle.
enum SpotlightClipFilter {
    static func items(from feed: [ClipFeedItem], query: String) -> [ClipFeedItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return feed }
        return feed.filter { item in
            switch item {
            case .text(let text, _), .link(let text, _):
                return text.localizedCaseInsensitiveContains(trimmed)
            case .image(let image):
                if SpotlightClipRowModel.imageKind(image).localizedCaseInsensitiveContains(trimmed) {
                    return true
                }
                return SpotlightClipRowModel.imageTitle(image).localizedCaseInsensitiveContains(trimmed)
            }
        }
    }
}

/// Shared animation helpers for the split header capsule and result card.
private enum SpotlightClipMotion {
    static func headerAnimation(presented: Bool, reduceMotion: Bool) -> Animation? {
        guard !reduceMotion else { return nil }
        let curve = presented ? SpotlightClipLayout.openCurve : SpotlightClipLayout.closeCurve
        let duration = presented ? SpotlightClipLayout.headerOpenDuration : SpotlightClipLayout.headerCloseDuration
        return .timingCurve(curve.0, curve.1, curve.2, curve.3, duration: duration)
    }

    static func bodyAnimation(presented: Bool, reduceMotion: Bool) -> Animation? {
        guard !reduceMotion else { return nil }
        let curve = presented ? SpotlightClipLayout.openCurve : SpotlightClipLayout.closeCurve
        let duration = presented ? SpotlightClipLayout.bodyOpenDuration : SpotlightClipLayout.bodyCloseDuration
        return .timingCurve(curve.0, curve.1, curve.2, curve.3, duration: duration)
    }

    static func resizeAnimation(reduceMotion: Bool) -> Animation? {
        guard !reduceMotion else { return nil }
        let curve = SpotlightClipLayout.openCurve
        return .timingCurve(curve.0, curve.1, curve.2, curve.3, duration: SpotlightClipLayout.resizeDuration)
    }
}

/// Spotlight-style clipboard history panel: a floating glass search capsule
/// above a floating glass result card inside a single `GlassEffectContainer`
/// so both surfaces share the native Liquid Glass sampling region and rim.
struct SpotlightClipboardView: View {
    let model: AppModel
    @Bindable var state: SpotlightClipboardState
    let onCopy: (ClipFeedItem, Bool) -> Void
    let onPreferredHeightChange: (CGFloat) -> Void

    @FocusState private var searchFocused: Bool
    @State private var copyResetWork: DispatchWorkItem?
    @State private var saveResetWork: DispatchWorkItem?
    @Namespace private var glassNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var items: [ClipFeedItem] {
        SpotlightClipFilter.items(from: model.clipFeed, query: state.query)
    }

    var body: some View {
        let visible = items
        let bodyHeight = SpotlightClipLayout.bodyHeight(itemCount: visible.count)
        let headerShown = state.isHeaderPresented
        let bodyShown = state.isBodyPresented
        let listAnimation: Animation? = (bodyShown && !reduceMotion) ? .smooth(duration: 0.24) : nil

        GlassGroup(spacing: SpotlightClipLayout.headerGap) {
            VStack(spacing: SpotlightClipLayout.headerGap) {
                if headerShown {
                    header
                        .spotlightGlassMaterialize()
                        .onAppear { focusSearchField() }
                }
                if bodyShown {
                    resultCard(items: visible, height: bodyHeight)
                        .spotlightGlassMaterialize()
                }
            }
            .frame(width: SpotlightClipLayout.contentWidth, alignment: .top)
        }
        .padding(.top, SpotlightClipLayout.topBleed)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(listAnimation, value: visible.map(\.id))
        .animation(listAnimation, value: bodyHeight)
        .onAppear {
            focusSearchField()
        }
        .onChange(of: state.focusToken) { _, _ in
            focusSearchField()
        }
        .onChange(of: state.query) { _, _ in
            if state.selectedIndex != 0 { state.selectedIndex = 0 }
            state.isKeyboardSelected = false
        }
    }

    private var header: some View {
        let promptTitle = model.deviceName.flatMap { name in
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : "\(trimmed) Clipboard"
        } ?? "Phone Clipboard"

        return HStack(spacing: 14) {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: "smartphone")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(.white.opacity(0.95))
                    .frame(width: 26, height: 28, alignment: .center)
                Image(systemName: "list.clipboard.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(2)
                    .background(Circle().fill(Color.black.opacity(0.78)))
                    .offset(x: 5, y: 2)
            }
            .frame(width: 30, height: 30)
            .accessibilityHidden(true)

            TextField(
                "",
                text: $state.query,
                prompt: Text(promptTitle).foregroundColor(.white.opacity(0.68))
            )
            .textFieldStyle(.plain)
            .font(.system(size: 20, weight: .regular))
            .foregroundStyle(.white)
            .tint(.white.opacity(0.85))
            .focused($searchFocused)

            if !state.query.isEmpty {
                Button {
                    state.query = ""
                    focusSearchField()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(.white.opacity(0.55))
                        .frame(width: 24, height: 24)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Clear search")
                .accessibilityLabel("Clear search")
            }

            Menu {
                Button("Refresh from Phone") { model.refreshClipboard() }
                Button("Push Mac Clipboard to Phone") { model.pushClipboard() }
                Divider()
                Button("Clear History", role: .destructive) {
                    model.clearClipHistory()
                    state.selectedIndex = 0
                    state.isKeyboardSelected = false
                }
                .disabled(model.clipFeed.isEmpty)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.72))
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("More options")
        }
        .padding(.horizontal, 26)
        .frame(width: SpotlightClipLayout.contentWidth, height: SpotlightClipLayout.headerHeight)
        .spotlightGlass(
            cornerRadius: SpotlightClipLayout.headerHeight / 2,
            isHeader: true,
            glassID: "spotlightHeader",
            namespace: glassNamespace
        )
    }

    private func resultCard(items: [ClipFeedItem], height: CGFloat) -> some View {
        let shape = RoundedRectangle(
            cornerRadius: SpotlightClipLayout.bodyCornerRadius,
            style: .continuous
        )
        return Group {
            if items.isEmpty {
                emptyState
                    .transition(.opacity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(spacing: 0) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                let linkURL = item.text?.singleLinkURL
                                let preview = linkURL.flatMap { model.linkPreview(for: $0) }
                                let rowImage: ClipFeedImage? = {
                                    if case .image(let img) = item { return img }
                                    return nil
                                }()
                                SpotlightClipRow(
                                    row: SpotlightClipRowModel(item: item, preview: preview),
                                    isSelected: state.isKeyboardSelected
                                        && index == state.selectedIndex,
                                    isCopied: state.copiedID == item.id,
                                    isSaved: state.savedID == item.id,
                                    onHover: { hovering in
                                        if hovering {
                                            state.selectedIndex = index
                                            state.isKeyboardSelected = true
                                        }
                                    },
                                    onActivate: { onCopy(item, true) },
                                    onCopyButton: { copyFromButton(item) },
                                    onSaveButton: rowImage.map { image in
                                        { saveFromButton(image, id: item.id) }
                                    }
                                )
                                .id(item.id)
                                .transition(.opacity)
                                .task(id: item.id) {
                                    if let linkURL {
                                        model.ensureLinkPreview(for: linkURL)
                                    } else if let rowImage {
                                        model.ensureThumbnail(for: rowImage)
                                    }
                                }
                            }
                        }
                        .padding(.vertical, SpotlightClipLayout.bodyPadding)
                        .padding(.horizontal, SpotlightClipLayout.bodyPadding)
                    }
                    .clipShape(shape)
                    .transition(.opacity)
                    .onChange(of: state.selectedIndex) { _, index in
                        guard index >= 0, index < items.count else { return }
                        withAnimation(reduceMotion ? nil : .smooth(duration: 0.20)) {
                            proxy.scrollTo(items[index].id)
                        }
                    }
                }
            }
        }
        .frame(width: SpotlightClipLayout.contentWidth, height: height, alignment: .top)
        .spotlightGlass(
            cornerRadius: SpotlightClipLayout.bodyCornerRadius,
            isHeader: false,
            glassID: "spotlightBody",
            namespace: glassNamespace
        )
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "doc.on.clipboard")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.white.opacity(0.55))
            Text(state.query.isEmpty ? "No Clipboard Items" : "No Results")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
            Text(state.query.isEmpty
                 ? "Copy text, a link, or an image on your phone."
                 : "Try a different search.")
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.55))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(16)
    }

    private func copyFromButton(_ item: ClipFeedItem) {
        onCopy(item, false)
        state.copiedID = item.id
        copyResetWork?.cancel()
        let currentState = state
        let copiedID = item.id
        let work = DispatchWorkItem {
            if currentState.copiedID == copiedID {
                currentState.copiedID = nil
            }
        }
        copyResetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1, execute: work)
    }

    private func saveFromButton(_ image: ClipFeedImage, id: String) {
        model.saveImageToDownloads(image)
        state.savedID = id
        saveResetWork?.cancel()
        let currentState = state
        let work = DispatchWorkItem {
            if currentState.savedID == id {
                currentState.savedID = nil
            }
        }
        saveResetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1, execute: work)
    }

    private func focusSearchField() {
        DispatchQueue.main.async {
            searchFocused = true
        }
    }
}

/// One result row: leading thumbnail/glyph, title + "Kind · Copied <time>"
/// subtitle, and a circular copy button on the trailing edge.
struct SpotlightClipRow: View {
    let row: SpotlightClipRowModel
    let isSelected: Bool
    let isCopied: Bool
    var isSaved = false
    let onHover: (Bool) -> Void
    let onActivate: () -> Void
    let onCopyButton: () -> Void
    var onSaveButton: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var highlightShape: RoundedRectangle {
        // Concentric with the result card: outer corner radius minus padding.
        RoundedRectangle(
            cornerRadius: SpotlightClipLayout.bodyCornerRadius - SpotlightClipLayout.bodyPadding,
            style: .continuous
        )
    }

    var body: some View {
        HStack(spacing: 12) {
            leading

            VStack(alignment: .leading, spacing: 2) {
                Text(row.title)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .shadow(color: .black.opacity(0.35), radius: 1, x: 0, y: 0.5)

                Text(row.subtitle)
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(.white.opacity(0.72))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .shadow(color: .black.opacity(0.30), radius: 1, x: 0, y: 0.5)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                if let onSaveButton {
                    Button(action: onSaveButton) {
                        Image(systemName: isSaved ? "checkmark" : "arrow.down.to.line")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.95))
                            .contentTransition(.symbolEffect(.replace))
                            .frame(width: 32, height: 32)
                            .background(
                                Circle()
                                    .fill(Color.white.opacity(isSelected ? 0.28 : 0.20))
                                    .background(Circle().fill(Color.black.opacity(0.28)))
                            )
                            .contentShape(Circle())
                            .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: isSaved)
                    }
                    .buttonStyle(.plain)
                    .help(isSaved ? "Saved to Downloads" : "Save to Downloads (↩)")
                    .accessibilityLabel("Save \(row.title) to Downloads")
                }

                if let linkURL = row.linkURL {
                    Button {
                        NSWorkspace.shared.open(linkURL)
                    } label: {
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.95))
                            .frame(width: 32, height: 32)
                            .background(
                                Circle()
                                    .fill(Color.white.opacity(isSelected ? 0.28 : 0.20))
                                    .background(Circle().fill(Color.black.opacity(0.28)))
                            )
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Open in browser (↩)")
                    .accessibilityLabel("Open \(row.title) in browser")
                }

                Button(action: onCopyButton) {
                    Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.95))
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 32, height: 32)
                        .background(
                            Circle()
                                .fill(Color.white.opacity(isSelected ? 0.28 : 0.20))
                                .background(Circle().fill(Color.black.opacity(0.28)))
                        )
                        .contentShape(Circle())
                        .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: isCopied)
                }
                .buttonStyle(.plain)
                .help(isCopied ? "Copied" : (row.linkURL != nil || onSaveButton != nil ? "Copy (⇧↩)" : "Copy (↩)"))
                .accessibilityLabel("Copy \(row.title)")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: SpotlightClipLayout.rowHeight)
        .background(
            highlightShape.fill(
                Color.white.opacity(isSelected ? 0.14 : 0)
            )
        )
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isSelected)
        .contentShape(highlightShape)
        .onTapGesture(perform: onActivate)
        .onHover(perform: onHover)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(row.title), \(row.subtitle)")
        .accessibilityAddTraits(.isButton)
    }

    private var leading: some View {
        let thumbShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return ZStack(alignment: .bottomTrailing) {
            if let image = row.thumbnail {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 40, height: 40)
                    .clipped()
                    .clipShape(thumbShape)
                    .overlay(
                        thumbShape.strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
                    )
            } else if let favicon = row.favicon {
                Image(nsImage: favicon)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 24, height: 24)
                    .frame(width: 40, height: 40)
                    .background(thumbShape.fill(Color.white.opacity(0.10)))
                    .clipShape(thumbShape)
                    .overlay(
                        thumbShape.strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
                    )
            } else if row.symbolName == "doc.text.fill" {
                Image(nsImage: SpotlightClipRowModel.plainTextIcon)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 40, height: 40)
            } else {
                Image(systemName: row.symbolName)
                    .font(.system(size: row.linkURL != nil ? 20 : 28, weight: .regular))
                    .foregroundStyle(.white.opacity(0.95))
                    .frame(width: 40, height: 40)
            }

            if row.thumbnail != nil, let favicon = row.favicon {
                Image(nsImage: favicon)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 14, height: 14)
                    .padding(2)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Color.black.opacity(0.72))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                    )
                    .offset(x: 4, y: 4)
            }
        }
        .frame(width: 40, height: 40)
    }
}

/// Native Liquid Glass on macOS 26+: the header layers a glossy black
/// top-to-clear gradient directly over clear glass (matching real Spotlight's
/// dark top + refracting bottom edge); the result card stays clear glass.
struct SpotlightGlassModifier: ViewModifier {
    let cornerRadius: CGFloat
    let isHeader: Bool
    let glassID: String
    let namespace: Namespace.ID

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    @ViewBuilder
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(macOS 26.0, *), !reduceTransparency {
            content
                .background {
                    if isHeader {
                        shape.fill(
                            LinearGradient(
                                stops: [
                                    .init(color: Color.black.opacity(0.94), location: 0.0),
                                    .init(color: Color.black.opacity(0.80), location: 0.30),
                                    .init(color: Color.black.opacity(0.38), location: 0.62),
                                    .init(color: Color.black.opacity(0.0), location: 1.0),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                    } else {
                        // Feathered inner frost: keeps the outer ~12pt rim and
                        // corners pure `.clear` glass while softening text behind rows.
                        ZStack {
                            SpotlightBackdropBlur(cornerRadius: max(0, cornerRadius - 10))
                                .opacity(contrast == .increased ? 0.92 : 0.68)
                                .mask {
                                    RoundedRectangle(
                                        cornerRadius: max(0, cornerRadius - 12),
                                        style: .continuous
                                    )
                                    .padding(12)
                                    .blur(radius: 10)
                                }
                            shape.fill(Color.black.opacity(contrast == .increased ? 0.42 : 0.20))
                        }
                        .clipShape(shape)
                        .allowsHitTesting(false)
                    }
                }
                .glassEffect(.clear, in: shape)
                .liquidGlassID(glassID, in: namespace)
                .overlay {
                    if isHeader {
                        shape.strokeBorder(
                            LinearGradient(
                                colors: edgeColors,
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 0.5
                        )
                        .allowsHitTesting(false)
                    }
                }
                .shadow(color: .black.opacity(isHeader ? 0.34 : 0.38), radius: 26, x: 0, y: 12)
        } else {
            content.background {
                SpotlightGlassSurface(cornerRadius: cornerRadius, isHeader: isHeader)
            }
        }
    }

    private var edgeColors: [Color] {
        [
            Color.white.opacity(0.14),
            Color.white.opacity(0.02),
            Color.white.opacity(0.10),
        ]
    }
}

extension View {
    @ViewBuilder
    fileprivate func spotlightGlassMaterialize() -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffectTransition(.materialize)
        } else {
            self.transition(.opacity)
        }
    }

    func spotlightGlass(
        cornerRadius: CGFloat,
        isHeader: Bool,
        glassID: String,
        namespace: Namespace.ID
    ) -> some View {
        modifier(
            SpotlightGlassModifier(
                cornerRadius: cornerRadius,
                isHeader: isHeader,
                glassID: glassID,
                namespace: namespace
            )
        )
    }
}

/// Dark HUD glass fallback used before macOS 26 and when Reduce Transparency is
/// on. Behind-window blur is an NSVisualEffectView with a rounded mask (SwiftUI
/// masks do not reliably keep backdrop layers), then a black tint, a top light
/// gradient and a rim light, following the Spotlight look of Lightspot/MacClipboard.
struct SpotlightGlassSurface: View {
    let cornerRadius: CGFloat
    let isHeader: Bool

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let tintOpacity: Double = isHeader ? 0.44 : 0.18
        ZStack {
            shape.fill(Color.black.opacity(0.30))
                .shadow(color: .black.opacity(0.36), radius: isHeader ? 22 : 24, x: 0, y: 12)

            if reduceTransparency {
                shape.fill(Color(white: 0.14))
            } else {
                SpotlightBackdropBlur(cornerRadius: cornerRadius)
                shape.fill(Color.black.opacity(tintOpacity))
                shape.fill(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.08),
                            .clear,
                            Color.black.opacity(0.12)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            }

            shape.strokeBorder(
                LinearGradient(
                    colors: [
                        Color.white.opacity(contrast == .increased ? 0.60 : 0.40),
                        Color.white.opacity(0.08),
                        Color.white.opacity(0.20)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: 0.9
            )
        }
        .allowsHitTesting(false)
    }
}

/// Blurs whatever sits behind the panel window, masked to a rounded rect.
struct SpotlightBackdropBlur: NSViewRepresentable {
    let cornerRadius: CGFloat

    func makeNSView(context: Context) -> SpotlightBlurView {
        let view = SpotlightBlurView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.isEmphasized = true
        view.appearance = NSAppearance(named: .darkAqua)
        view.cornerRadius = cornerRadius
        return view
    }

    func updateNSView(_ nsView: SpotlightBlurView, context: Context) {
        nsView.cornerRadius = cornerRadius
    }
}

final class SpotlightBlurView: NSVisualEffectView {
    var cornerRadius: CGFloat = 0 {
        didSet {
            if cornerRadius != oldValue { needsLayout = true }
        }
    }

    private var maskKey = ""

    override func layout() {
        super.layout()
        guard bounds.width > 0, bounds.height > 0 else { return }
        let key = "\(bounds.width)x\(bounds.height)-\(cornerRadius)"
        guard key != maskKey else { return }
        maskKey = key
        let mask = NSImage(size: bounds.size)
        mask.lockFocus()
        NSColor.white.setFill()
        NSBezierPath(
            roundedRect: NSRect(origin: .zero, size: bounds.size),
            xRadius: cornerRadius,
            yRadius: cornerRadius
        ).fill()
        mask.unlockFocus()
        maskImage = mask
    }
}
