import AppKit
import Observation
import SwiftUI

/// Detached Liquid Glass notices anchored below the menu bar popover:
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
        GlassGroup(spacing: 8) {
            VStack(alignment: .leading, spacing: 8) {
                if let presentation = model.errorPresentation {
                    NoticeCard(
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

                phoneNotice

                if let expiresAt = model.caffeinateExpiresAt {
                    CaffeinateNoticeCard(expiresAt: expiresAt) {
                        model.stopCaffeinate(reason: "user stop")
                    }
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.28, dampingFraction: 0.86), value: model.errorText)
            .animation(.spring(response: 0.28, dampingFraction: 0.86), value: model.caffeinateExpiresAt)
        }
    }

    @ViewBuilder
    private var phoneNotice: some View {
        switch model.phoneUpdateState {
        case .idle:
            EmptyView()
        case .updating(let phase):
            NoticeCard(
                title: "Updating Android app",
                detail: phase,
                symbol: nil,
                tint: .accentColor,
                showsSpinner: true
            )
            .transition(.move(edge: .top).combined(with: .opacity))
        case .updated:
            NoticeCard(
                title: "Android app updated to \(SetupConfig.bundledAppVersionName)",
                detail: nil,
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
                title: "Couldn’t update Android app",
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

/// Editorial clear Liquid Glass card: crisp header row, untruncated detail
/// copy, bottom action row, and hover-pausing auto-dismiss.
private struct NoticeCard: View {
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
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                if showsSpinner {
                    ProgressView()
                        .controlSize(.small)
                        .tint(tint)
                        .frame(width: 16, height: 16)
                        .accessibilityLabel("Updating")
                } else if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(tint)
                        .symbolReplaceTransition()
                        .accessibilityHidden(true)
                }

                Text(title)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                if detail != nil {
                    if let onDismiss, action == nil {
                        NoticeDismissButton(action: onDismiss)
                    }
                } else {
                    if let action {
                        NoticeActionButton(title: action.title, tint: tint, action: action.handler)
                    }
                    if let onDismiss {
                        NoticeDismissButton(action: onDismiss)
                    }
                }
            }

            if let detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineSpacing(1.5)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(detail)

                if let action {
                    HStack(spacing: 8) {
                        Spacer(minLength: 0)
                        if let onDismiss {
                            NoticeSecondaryButton(title: "Dismiss", action: onDismiss)
                        }
                        NoticeActionButton(title: action.title, tint: tint, action: action.handler)
                    }
                    .padding(.top, 2)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, detail == nil ? 10 : 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(NoticeGlassSurface(shape: shape, reduceTransparency: reduceTransparency))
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
}

/// Subtle neutral capsule button for secondary toast actions (e.g. Dismiss).
private struct NoticeSecondaryButton: View {
    let title: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(isHovered ? .primary : .secondary)
                .padding(.horizontal, 11)
                .padding(.vertical, 4)
                .background(Color.primary.opacity(isHovered ? 0.14 : 0.08), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
    }
}

/// One clean clear Liquid Glass layer per toast — no dark scrim, no gradient.
private struct NoticeGlassSurface: ViewModifier {
    let shape: RoundedRectangle
    let reduceTransparency: Bool

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(Color(nsColor: .windowBackgroundColor), in: shape)
                .overlay(shape.strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.8))
        } else if #available(macOS 26.0, *) {
            content
                .glassEffect(.clear, in: shape)
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .overlay(shape.strokeBorder(Color.white.opacity(0.18), lineWidth: 0.8))
                .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
        }
    }
}

private struct CaffeinateNoticeCard: View {
    let expiresAt: Date
    let onStop: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            let remaining = max(1, Int(ceil(expiresAt.timeIntervalSince(context.date) / 60)))
            NoticeCard(
                title: "Display Awake · \(remaining)m",
                detail: nil,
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
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(tint)
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .frame(minWidth: 46)
                .background(tint.opacity(isHovered ? 0.24 : 0.16), in: Capsule())
                .overlay(Capsule().strokeBorder(tint.opacity(isHovered ? 0.45 : 0.28), lineWidth: 0.8))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
    }
}

/// Subtle circular dismiss button without nested glass.
private struct NoticeDismissButton: View {
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(isHovered ? .primary : .secondary)
                .frame(width: 22, height: 22)
                .background(Color.primary.opacity(isHovered ? 0.14 : 0.08), in: Circle())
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
/// panel 6pt below the menu bar popover so the collapsed shade never clips it.
final class DetachedNoticeToastController {
    static let toastWidth: CGFloat = 344
    static let shadowPadding: CGFloat = 10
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
        // Parent popover frame sits above the toast; subtract shadowPadding so
        // the visible glass edge sits cleanly `verticalGap` below the popover.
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
