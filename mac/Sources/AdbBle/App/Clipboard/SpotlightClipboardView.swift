import SwiftUI

/// Geometry shared by the SwiftUI view and the panel controller so the window
/// always fits the two floating glass surfaces (search capsule + result card).
struct SpotlightClipboardView: View {
    let model: AppModel
    @Bindable var state: SpotlightClipboardState
    let onCopy: (ClipFeedItem, Bool) -> Void
    let onPreferredHeightChange: (CGFloat) -> Void

    @FocusState var searchFocused: Bool
    @State var copyResetWork: DispatchWorkItem?
    @State var saveResetWork: DispatchWorkItem?
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    var items: [ClipFeedItem] {
        SpotlightClipFilter.items(from: model.clipboard.clipFeed, query: state.query)
    }

    var body: some View {
        let visible = items
        let bodyHeight = SpotlightClipLayout.bodyHeight(itemCount: visible.count)
        let headerShown = state.isHeaderPresented
        let bodyShown = state.isBodyPresented
        let listAnimation: Animation? = (bodyShown && !reduceMotion) ? .smooth(duration: 0.24) : nil

        VStack(spacing: SpotlightClipLayout.headerGap) {
            if headerShown {
                header
                    .zIndex(2)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .scale(scale: 0.96, anchor: .top).combined(with: .opacity)
                    )
                    .onAppear { focusSearchField() }
            }
            if bodyShown {
                resultCard(items: visible, height: bodyHeight)
                    .zIndex(1)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .asymmetric(
                                insertion: .offset(y: -14)
                                    .combined(with: .scale(scale: 0.97, anchor: .top))
                                    .combined(with: .opacity),
                                removal: .offset(y: -10)
                                    .combined(with: .scale(scale: 0.98, anchor: .top))
                                    .combined(with: .opacity)
                            )
                    )
            }
        }
        .frame(width: SpotlightClipLayout.contentWidth, alignment: .top)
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

    var header: some View {
        let promptTitle = model.device.deviceName.flatMap { name in
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : "\(trimmed) Clipboard"
        } ?? "Phone Clipboard"

        return HStack(spacing: 14) {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: "smartphone")
                    .font(.system(size: 22, weight: .regular))
                    .foregroundStyle(.white.opacity(0.72))
                    .frame(width: 26, height: 28, alignment: .center)
                Image(systemName: "list.clipboard.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white.opacity(0.88))
                    .padding(2)
                    .background(Circle().fill(Color.black.opacity(0.78)))
                    .offset(x: 5, y: 2)
            }
            .frame(width: 30, height: 30)
            .accessibilityHidden(true)

            TextField(
                "",
                text: $state.query,
                prompt: Text(promptTitle).foregroundColor(.white.opacity(0.56))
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
                Button("Refresh from Phone") { model.clipboard.refreshClipboard() }
                Button("Push Mac Clipboard to Phone") { model.clipboard.pushClipboard() }
                Divider()
                Button("Clear History", role: .destructive) {
                    model.clipboard.clearClipHistory()
                    state.selectedIndex = 0
                    state.isKeyboardSelected = false
                }
                .disabled(model.clipboard.clipFeed.isEmpty)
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
            isHeader: true
        )
    }

    func resultCard(items: [ClipFeedItem], height: CGFloat) -> some View {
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
                                let preview = linkURL.flatMap { model.link.linkPreview(for: $0) }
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
                                        model.link.ensureLinkPreview(for: linkURL)
                                    } else if let rowImage {
                                        model.clipboard.ensureThumbnail(for: rowImage)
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
            isHeader: false
        )
    }

    var emptyState: some View {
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

    func copyFromButton(_ item: ClipFeedItem) {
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

    func saveFromButton(_ image: ClipFeedImage, id: String) {
        model.clipboard.saveImageToDownloads(image)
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

    func focusSearchField() {
        DispatchQueue.main.async {
            searchFocused = true
        }
    }
}
