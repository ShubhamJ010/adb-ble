import SwiftUI

/// Menu bar Quick events tile grid (Snapzy-style rounded Liquid Glass tiles).
/// Events are created and pinned in Settings → Event bridge; clicking a tile emits immediately.
struct QuickEventsCard: View {
    let events: EventStore

    @State private var flashedTopic: String?
    @State private var flashTask: Task<Void, Never>?

    private let columns = [
        GridItem(.flexible(), spacing: 8),
        GridItem(.flexible(), spacing: 8)
    ]

    var body: some View {
        let cardShape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let pinned = events.menuBarEvents
        let connected = events.isBleConnected()

        VStack(alignment: .leading, spacing: 8) {
            if pinned.isEmpty {
                emptyHint
            } else {
                GlassGroup(spacing: 8) {
                    LazyVGrid(columns: columns, spacing: 8) {
                        ForEach(pinned) { item in
                            eventTile(item, connected: connected)
                        }
                    }
                }
            }

            if let latest = events.visibleReceived.first {
                lastReceivedRow(latest)
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.03), in: cardShape)
        .overlay(
            cardShape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        )
        .onDisappear { flashTask?.cancel() }
    }

    private func eventTile(_ item: SavedEvent, connected: Bool) -> some View {
        let flashed = flashedTopic == item.topic
        let tileShape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return Button {
            guard connected else { return }
            events.emitToPhone(topic: item.topic, payload: item.payload)
            flashedTopic = item.topic
            flashTask?.cancel()
            flashTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(700))
                guard !Task.isCancelled else { return }
                if flashedTopic == item.topic { flashedTopic = nil }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: flashed ? "checkmark.circle.fill" : "arrow.up.circle.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(flashed ? Color.green : (connected ? Color.accentColor : Color.secondary))
                    .symbolReplaceTransition()

                VStack(alignment: .leading, spacing: 1) {
                    Text(item.topic)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(connected ? .primary : .secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let payload = item.payload, !payload.isEmpty {
                        Text(payload)
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
            .contentShape(tileShape)
            .liquidGlass(
                tint: flashed ? .green : nil,
                tintOpacity: flashed ? 0.25 : 0,
                interactive: connected,
                in: tileShape,
                fallbackMaterial: .thinMaterial
            )
        }
        .buttonStyle(.plain)
        .disabled(!connected)
        .opacity(connected ? 1 : 0.6)
        .help(connected ? tileHelp(item) : "Bluetooth disconnected")
        .accessibilityLabel("Send event \(item.topic)")
    }

    private func tileHelp(_ item: SavedEvent) -> String {
        if let payload = item.payload, !payload.isEmpty {
            return "Send \(item.topic) \(payload)"
        }
        return "Send \(item.topic)"
    }

    private var emptyHint: some View {
        HStack(spacing: 6) {
            Image(systemName: "bolt.horizontal")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.tertiary)
            Text("Pin an event in Settings → Event bridge")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
    }

    private func lastReceivedRow(_ item: AggregatedEvent) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.down.left")
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(.blue)
            Text(EventStore.compactCount(item.count))
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(.blue)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color.blue.opacity(0.14), in: Capsule())
            Text(item.topic)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.primary.opacity(0.84))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            TimelineView(.periodic(from: .now, by: 15)) { context in
                Text(EventStore.compactAge(item.lastDate, relativeTo: context.date))
                    .font(.system(size: 10))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            Color.primary.opacity(0.035),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .help("Last received event")
    }
}
