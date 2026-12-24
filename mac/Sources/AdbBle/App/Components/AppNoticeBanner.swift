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
                })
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
                onDismiss: {
                    model.phoneUpdateState = .idle
                }
            )
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}

/// Liquid Glass lensing card with subtle dark scrim + specular edge rim.
private struct NoticeCard: View {
    let title: String
    let detail: String?
    let symbol: String?
    let tint: Color
    var showsSpinner = false
    var action: (title: String, handler: () -> Void)?
    var onDismiss: (() -> Void)?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        HStack(alignment: detail == nil ? .center : .top, spacing: 9) {
            ZStack {
                if showsSpinner {
                    ProgressView()
                        .controlSize(.small)
                        .tint(tint)
                        .accessibilityLabel("Updating")
                } else if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(tint)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: 20, height: 20)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.96))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let detail {
                    Text(detail)
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.72))
                        .lineLimit(3)
                        .truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(detail)
                }
            }

            Spacer(minLength: 4)

            if let action {
                GlassCapsuleButton(title: action.title, tint: tint, action: action.handler)
            }
            if let onDismiss {
                GlassDismissButton(action: onDismiss)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            shape.fill(Color.black.opacity(0.24))
                .allowsHitTesting(false)
        }
        .liquidGlass(tint: tint, tintOpacity: 0.14, clear: true, in: shape, fallbackMaterial: .ultraThinMaterial)
        .overlay {
            shape.strokeBorder(
                LinearGradient(
                    colors: [
                        Color.white.opacity(0.32),
                        tint.opacity(0.22),
                        Color.white.opacity(0.08),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: 0.85
            )
            .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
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

/// Interactive Liquid Glass capsule button for notice actions (Done / Retry / Stop).
private struct GlassCapsuleButton: View {
    let title: String
    let tint: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white.opacity(0.95))
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .frame(minWidth: 50)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .liquidGlass(
            tint: tint,
            tintOpacity: 0.42,
            interactive: true,
            in: Capsule()
        )
    }
}

/// Interactive circular Liquid Glass dismiss button.
private struct GlassDismissButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(.white.opacity(0.88))
                .frame(width: 22, height: 22)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .liquidGlass(
            tint: .white,
            tintOpacity: 0.14,
            interactive: true,
            in: Circle()
        )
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
