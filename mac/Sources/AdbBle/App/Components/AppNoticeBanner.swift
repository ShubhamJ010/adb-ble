import AppKit
import Observation
import SwiftUI

/// Visual style for the detached notices floating below the menu bar panel.
enum NoticeToastStyle: String, CaseIterable, Identifiable {
    case card
    case capsule

    var id: String { rawValue }

    var label: String {
        switch self {
        case .card: return "Card"
        case .capsule: return "Capsule"
        }
    }
}

/// Detached notices anchored below the menu bar panel:
/// errors (`model.errorText`), phone-app update state, and Display Awake.
/// Lives in its own child panel so the collapsed device shade never clips it.
struct AppNoticeBanner: View {
    @Bindable var model: AppModel

    static func hasContent(for model: AppModel) -> Bool {
        if model.errorPresentation != nil { return true }
        if model.caffeinateExpiresAt != nil { return true }
        if case .idle = model.phoneUpdateState { return false }
        return true
    }

    var body: some View {
        let style = model.noticeToastStyle
        VStack(alignment: .center, spacing: 7) {
            if let presentation = model.errorPresentation {
                NoticeCard(
                    style: style,
                    title: presentation.title,
                    detail: presentation.detail,
                    symbol: "exclamationmark.triangle.fill",
                    tint: .orange,
                    autoDismissAfter: 8,
                    onDismiss: {
                        model.errorText = nil
                    }
                )
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            phoneNotice(style: style)

            if let expiresAt = model.caffeinateExpiresAt {
                CaffeinateNoticeCard(style: style, expiresAt: expiresAt) {
                    model.stopCaffeinate(reason: "user stop")
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: model.errorText)
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: model.caffeinateExpiresAt)
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: model.noticeToastStyleRaw)
    }

    @ViewBuilder
    private func phoneNotice(style: NoticeToastStyle) -> some View {
        switch model.phoneUpdateState {
        case .idle:
            EmptyView()
        case .updating(let phase):
            NoticeCard(
                style: style,
                title: "Updating Android app",
                detail: phase,
                symbol: nil,
                tint: .blue,
                showsSpinner: true
            )
            .transition(.move(edge: .top).combined(with: .opacity))
        case .updated:
            NoticeCard(
                style: style,
                title: "Android app updated",
                detail: "Version \(SetupConfig.bundledAppVersionName) is now running",
                symbol: "checkmark.circle.fill",
                tint: .green,
                action: ("Done", {
                    model.phoneUpdateState = .idle
                }),
                autoDismissAfter: 5,
                onAutoDismiss: {
                    model.phoneUpdateState = .idle
                }
            )
            .transition(.move(edge: .top).combined(with: .opacity))
        case .failed(let message):
            NoticeCard(
                style: style,
                title: "Update failed",
                detail: message,
                symbol: "exclamationmark.circle.fill",
                tint: .orange,
                action: ("Retry", {
                    Task { await model.updatePhoneApp() }
                }),
                autoDismissAfter: 8,
                onDismiss: {
                    model.phoneUpdateState = .idle
                }
            )
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}

/// Renders either the default **Card** (matching the menu bar sibling rows)
/// or the slim **Capsule** style selected in Settings.
private struct NoticeCard: View {
    let style: NoticeToastStyle
    let title: String
    let detail: String?
    let symbol: String?
    let tint: Color
    var showsSpinner = false
    var action: (title: String, handler: () -> Void)?
    var autoDismissAfter: TimeInterval?
    var onAutoDismiss: (() -> Void)?
    var onDismiss: (() -> Void)?

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var isHovered = false

    private struct AutoDismissKey: Equatable {
        let title: String
        let detail: String?
        let isHovered: Bool
        let delay: TimeInterval?
    }

    var body: some View {
        Group {
            switch style {
            case .card:
                cardBody
            case .capsule:
                capsuleBody
            }
        }
        .onHover { isHovered = $0 }
        .task(id: AutoDismissKey(title: title, detail: detail, isHovered: isHovered, delay: autoDismissAfter)) {
            guard let delay = autoDismissAfter, !isHovered else { return }
            let dismiss = onAutoDismiss ?? onDismiss
            guard let dismiss else { return }
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            dismiss()
        }
        .accessibilityElement(children: .contain)
    }

    /// Variant A (default): 360pt matched sibling row with warm dark glass,
    /// 34x34 rounded-square tinted icon tile, stacked title/detail, and trailing controls.
    private var cardBody: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return HStack(spacing: 11) {
            leadingTile

            VStack(alignment: .leading, spacing: 1.5) {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.95))
                    .lineLimit(1)
                    .truncationMode(.tail)

                if let detail {
                    Text(detail)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(detail)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let action {
                NoticeActionButton(title: action.title, tint: tint, action: action.handler)
            }
            if let onDismiss {
                NoticeDismissButton(action: onDismiss)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(NoticeGlassSurface(shape: shape, borderTint: tint, reduceTransparency: reduceTransparency))
    }

    /// Variant C: slim centered pill with status dot/spinner and compact controls.
    private var capsuleBody: some View {
        let shape = Capsule()
        return HStack(spacing: 7) {
            if showsSpinner {
                ProgressView()
                    .controlSize(.mini)
                    .tint(tint)
                    .frame(width: 11, height: 11)
                    .accessibilityLabel("Updating")
            } else {
                Circle()
                    .fill(tint)
                    .frame(width: 7, height: 7)
                    .shadow(color: tint.opacity(0.6), radius: 4)
                    .accessibilityHidden(true)
            }

            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.primary.opacity(0.92))
                .lineLimit(1)

            if let detail {
                Text("·")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary.opacity(0.5))
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(detail)
            }

            if let action {
                NoticeActionButton(title: action.title, tint: tint, compact: true, action: action.handler)
            }
            if let onDismiss {
                NoticeDismissButton(size: 20, action: onDismiss)
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, (onDismiss != nil || action != nil) ? 6 : 12)
        .frame(height: 32)
        .frame(maxWidth: DetachedNoticeToastController.toastWidth)
        .fixedSize(horizontal: true, vertical: false)
        .modifier(NoticeGlassSurface(shape: shape, borderTint: nil, reduceTransparency: reduceTransparency))
    }

    private var leadingTile: some View {
        let tileShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return ZStack {
            tileShape
                .fill(
                    LinearGradient(
                        colors: [tint.opacity(0.30), tint.opacity(0.18)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            tileShape
                .strokeBorder(tint.opacity(0.34), lineWidth: 0.7)

            if showsSpinner {
                ProgressView()
                    .controlSize(.small)
                    .tint(tint)
                    .accessibilityLabel("Updating")
            } else if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(tint)
                    .symbolReplaceTransition()
                    .accessibilityHidden(true)
            }
        }
        .frame(width: 34, height: 34)
    }
}

/// Warm dark behind-window surface matching the menu bar panel above.
private struct NoticeGlassSurface<S: InsettableShape>: ViewModifier {
    let shape: S
    let borderTint: Color?
    let reduceTransparency: Bool

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(Color(nsColor: .windowBackgroundColor), in: shape)
                .overlay(shape.strokeBorder(borderTint?.opacity(0.30) ?? Color.primary.opacity(0.16), lineWidth: 0.75))
                .shadow(color: .black.opacity(0.28), radius: 10, y: 4)
        } else {
            content
                .background {
                    ZStack {
                        shape.fill(.ultraThinMaterial)
                        shape.fill(Color(red: 0.16, green: 0.14, blue: 0.13).opacity(0.58))
                    }
                }
                .overlay(
                    shape.strokeBorder(
                        borderTint?.opacity(0.24) ?? Color.white.opacity(0.14),
                        lineWidth: 0.75
                    )
                )
                .shadow(color: .black.opacity(0.36), radius: 12, y: 5)
        }
    }
}

private struct CaffeinateNoticeCard: View {
    let style: NoticeToastStyle
    let expiresAt: Date
    let onStop: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            let remaining = max(1, Int(ceil(expiresAt.timeIntervalSince(context.date) / 60)))
            NoticeCard(
                style: style,
                title: "Display Awake · \(remaining)m",
                detail: style == .card ? "Keeping your Mac screen on" : nil,
                symbol: "cup.and.saucer.fill",
                tint: .orange,
                action: ("Stop", onStop)
            )
        }
    }
}

/// Subtle tinted capsule action button without nested glass.
private struct NoticeActionButton: View {
    let title: String
    let tint: Color
    var compact = false
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: compact ? 10 : 10.5, weight: .semibold))
                .foregroundStyle(tint)
                .padding(.horizontal, compact ? 8 : 10)
                .frame(height: compact ? 20 : 24)
                .background(tint.opacity(isHovered ? 0.28 : 0.18), in: Capsule())
                .overlay(Capsule().strokeBorder(tint.opacity(isHovered ? 0.48 : 0.32), lineWidth: 0.7))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
    }
}

/// Subtle circular dismiss button without nested glass.
private struct NoticeDismissButton: View {
    var size: CGFloat = 22
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: size <= 20 ? 8.5 : 9.5, weight: .bold))
                .foregroundStyle(isHovered ? .primary : .secondary)
                .frame(width: size, height: size)
                .background(Color.primary.opacity(isHovered ? 0.15 : 0.08), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .accessibilityLabel("Dismiss")
        .help("Dismiss")
    }
}

// MARK: - Detached toast child panel

private struct NoticeHostMetrics: Equatable {
    let hasContent: Bool
    let height: CGFloat
}

private struct NoticeHostHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct DetachedNoticeRootView: View {
    @Bindable var model: AppModel
    let onMetrics: (NoticeHostMetrics) -> Void

    var body: some View {
        let hasContent = AppNoticeBanner.hasContent(for: model)
        Group {
            if hasContent {
                AppNoticeBanner(model: model)
            } else {
                Color.clear.frame(height: 0)
            }
        }
        .frame(width: DetachedNoticeToastController.toastWidth, alignment: .top)
        .padding(DetachedNoticeToastController.shadowPadding)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            GeometryReader { proxy in
                Color.clear.preference(key: NoticeHostHeightKey.self, value: proxy.size.height)
            }
        )
        .onPreferenceChange(NoticeHostHeightKey.self) { height in
            onMetrics(NoticeHostMetrics(hasContent: hasContent, height: height))
        }
        .onChange(of: hasContent) { _, newValue in
            if !newValue {
                onMetrics(NoticeHostMetrics(hasContent: false, height: 0))
            }
        }
    }
}

/// Hosts `AppNoticeBanner` in a borderless, transparent, non-activating child
/// panel 6pt below the menu bar panel so the collapsed shade never clips it.
final class DetachedNoticeToastController {
    static let toastWidth: CGFloat = 360
    static let shadowPadding: CGFloat = 12
    private static let verticalGap: CGFloat = 6

    private weak var parentWindow: NSWindow?
    private let panel: NSPanel
    private var frameObservers: [NSObjectProtocol] = []
    private var lastMetrics = NoticeHostMetrics(hasContent: false, height: 0)

    init(model: AppModel) {
        let panel = NSPanel(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: Self.toastWidth + Self.shadowPadding * 2,
                height: 1
            ),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
        self.panel = panel

        let hosting = NSHostingController(
            rootView: DetachedNoticeRootView(model: model) { [weak self] metrics in
                self?.applyMetrics(metrics)
            }
        )
        hosting.view.wantsLayer = true
        hosting.view.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentViewController = hosting
    }

    func attach(to parent: NSWindow) {
        detachObservers()
        parentWindow = parent
        let center = NotificationCenter.default
        for name in [NSWindow.didResizeNotification, NSWindow.didMoveNotification] {
            frameObservers.append(
                center.addObserver(forName: name, object: parent, queue: .main) { [weak self] _ in
                    self?.reposition()
                }
            )
        }
        reposition()
    }

    func dismiss() {
        detachObservers()
        if let parent = parentWindow, panel.parent === parent {
            parent.removeChildWindow(panel)
        }
        parentWindow = nil
        panel.orderOut(nil)
        panel.contentViewController = nil
    }

    private func detachObservers() {
        for observer in frameObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        frameObservers.removeAll()
    }

    private func applyMetrics(_ metrics: NoticeHostMetrics) {
        lastMetrics = metrics
        reposition()
    }

    private func reposition() {
        guard let parent = parentWindow else {
            panel.orderOut(nil)
            return
        }
        guard lastMetrics.hasContent, lastMetrics.height > Self.shadowPadding * 2 + 4 else {
            if panel.parent === parent {
                parent.removeChildWindow(panel)
            }
            panel.orderOut(nil)
            return
        }

        let totalWidth = Self.toastWidth + Self.shadowPadding * 2
        let totalHeight = ceil(lastMetrics.height)
        let parentFrame = parent.frame
        var originX = round(parentFrame.midX - totalWidth / 2)
        // Parent panel frame sits above the toast; subtract shadowPadding so
        // the visible glass edge sits cleanly `verticalGap` below the panel.
        var originY = round(parentFrame.minY - totalHeight + Self.shadowPadding - Self.verticalGap)

        if let visible = (parent.screen ?? NSScreen.main)?.visibleFrame {
            originX = min(max(originX, visible.minX + 6), visible.maxX - totalWidth - 6)
            if originY + Self.shadowPadding < visible.minY + 6 {
                originY = visible.minY + 6 - Self.shadowPadding
            }
        }

        panel.setFrame(
            NSRect(x: originX, y: originY, width: totalWidth, height: totalHeight),
            display: true
        )
        if panel.parent !== parent {
            parent.addChildWindow(panel, ordered: .above)
        }
        panel.orderFront(nil)
    }
}
