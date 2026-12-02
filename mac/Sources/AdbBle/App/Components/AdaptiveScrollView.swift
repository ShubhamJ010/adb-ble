import SwiftUI

/// Sizes itself to its content so the popover grows with each tab, then
/// scrolls once the content would run past the usable screen height.
struct AdaptiveScrollView<Content: View>: View {
    let maxHeight: CGFloat
    let isScrollDisabled: Bool
    let content: Content

    @State private var contentHeight: CGFloat = 320
    @State private var fadeState = ScrollEdgeFadeState()

    init(maxHeight: CGFloat, isScrollDisabled: Bool = false, @ViewBuilder content: () -> Content) {
        self.maxHeight = maxHeight
        self.isScrollDisabled = isScrollDisabled
        self.content = content()
    }

    var body: some View {
        ScrollView(.vertical) {
            content
                .background(
                    ScrollOffsetObserver(maxFade: 28) { next in
                        if abs(fadeState.topFade - next.topFade) > 0.5 || abs(fadeState.bottomFade - next.bottomFade) > 0.5 {
                            fadeState = next
                        }
                    }
                )
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: ContentHeightKey.self,
                            value: proxy.size.height
                        )
                    }
                )
        }
        .frame(height: clampedHeight)
        .scrollDisabled(isScrollDisabled)
        .scrollIndicators(needsScrolling ? .automatic : .never)
        .scrollEdgeFade(fadeState)
        .onPreferenceChange(ContentHeightKey.self) { height in
            guard height > 0, abs(contentHeight - height) > 0.5 else { return }
            contentHeight = height
        }
    }

    private var clampedHeight: CGFloat {
        min(max(contentHeight, 96), maxHeight)
    }

    private var needsScrolling: Bool {
        contentHeight > maxHeight + 0.5
    }
}

private struct ContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}
