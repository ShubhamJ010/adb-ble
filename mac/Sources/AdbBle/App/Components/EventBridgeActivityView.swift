import AdbBleControl
import SwiftUI

/// Settings surface for Event bridge:
/// - saved quick-run events (topic + optional JSON payload + pin-to-menu-bar toggle)
/// - `+ New` inline composer with optional JSON payload field
/// - deduplicated `Received` monitor (3 recent by default, shared `TimelineView` tick)
struct EventBridgeActivityView: View {
    let events: EventStore

    private static let defaultLimit = 3

    @State private var addingChip = false
    @State private var newTopic = ""
    @State private var newPayload = ""
    @State private var newShowInMenuBar = true
    @State private var flashedTopic: String?
    @State private var flashTask: Task<Void, Never>?
    @State private var showAll = false

    private var visibleEvents: [AggregatedEvent] {
        showAll ? events.visibleReceived : Array(events.visibleReceived.prefix(Self.defaultLimit))
    }

    private var trimmedTopic: String {
        newTopic.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedPayload: String {
        newPayload.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var payloadTooLarge: Bool {
        trimmedPayload.utf8.count > EventBridgeContract.maxPayloadBytes
    }

    private var canSave: Bool {
        EventBridgeContract.isValidTopic(trimmedTopic) && !payloadTooLarge
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            chipsSection
            receivedCard
        }
        .onDisappear { flashTask?.cancel() }
    }

    private var chipsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                GlassGroup(spacing: 6) {
                    HStack(spacing: 6) {
                        ForEach(events.savedEvents) { item in
                            savedChip(item)
                        }
                        Button {
                            addingChip.toggle()
                            newTopic = ""
                            newPayload = ""
                            newShowInMenuBar = true
                        } label: {
                            Label("New", systemImage: "plus")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.primary.opacity(0.85))
                                .padding(.horizontal, 10)
                                .frame(height: 26)
                                .contentShape(Capsule())
                                .liquidGlass(
                                    interactive: true,
                                    in: Capsule(),
                                    fallbackMaterial: .thinMaterial
                                )
                        }
                        .buttonStyle(.plain)
                        .help("Create a saved send event")
                    }
                }
            }

            if addingChip {
                newEventComposer
            }
        }
    }

    private var newEventComposer: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return VStack(alignment: .leading, spacing: 7) {
            TextField("topic (e.g. door.open)", text: $newTopic)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11.5, design: .monospaced))
                .onSubmit(saveEvent)

            TextField("optional JSON payload (e.g. {\"room\":\"studio\"})", text: $newPayload)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11, design: .monospaced))
                .onSubmit(saveEvent)

            if payloadTooLarge {
                Text("Payload exceeds \(EventBridgeContract.maxPayloadBytes) bytes.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.red)
            }

            HStack(spacing: 8) {
                Toggle("Show in menu bar", isOn: $newShowInMenuBar)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                Spacer()
                Button("Cancel") {
                    addingChip = false
                    newTopic = ""
                    newPayload = ""
                }
                .controlSize(.small)
                Button("Save", action: saveEvent)
                    .controlSize(.small)
                    .disabled(!canSave)
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.035), in: shape)
        .overlay(shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75))
    }

    private func savedChip(_ item: SavedEvent) -> some View {
        let flashed = flashedTopic == item.topic
        return HStack(spacing: 4) {
            Button {
                events.emitToPhone(topic: item.topic, payload: item.payload)
                flashedTopic = item.topic
                flashTask?.cancel()
                flashTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(700))
                    guard !Task.isCancelled else { return }
                    if flashedTopic == item.topic { flashedTopic = nil }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: flashed ? "checkmark" : "arrow.up")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(flashed ? Color.green : .secondary)
                    Text(item.topic)
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.primary.opacity(0.9))
                    if item.payload != nil {
                        Text("{}")
                            .font(.system(size: 9, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(chipHelp(item))

            Button {
                events.setSavedEventInMenuBar(topic: item.topic, show: !item.showInMenuBar)
            } label: {
                Image(systemName: item.showInMenuBar ? "pin.fill" : "pin")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(item.showInMenuBar ? Color.accentColor : .secondary.opacity(0.55))
                    .frame(width: 16, height: 16)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(item.showInMenuBar ? "Hide from menu bar" : "Show in menu bar")
            .accessibilityLabel(item.showInMenuBar ? "Unpin \(item.topic) from menu bar" : "Pin \(item.topic) to menu bar")
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .frame(height: 26)
        .liquidGlass(
            tint: flashed ? .green : nil,
            tintOpacity: flashed ? 0.25 : 0,
            interactive: true,
            in: Capsule(),
            fallbackMaterial: .thinMaterial
        )
        .contextMenu {
            Button(item.showInMenuBar ? "Hide from menu bar" : "Show in menu bar") {
                events.setSavedEventInMenuBar(topic: item.topic, show: !item.showInMenuBar)
            }
            Button("Remove", role: .destructive) {
                events.removeSavedEvent(topic: item.topic)
            }
        }
    }

    private func chipHelp(_ item: SavedEvent) -> String {
        if let payload = item.payload, !payload.isEmpty {
            return "Send \(item.topic) \(payload) to phone (right-click for options)"
        }
        return "Send \(item.topic) to phone (right-click for options)"
    }

    private var receivedCard: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("Received")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                if events.visibleReceived.count > Self.defaultLimit {
                    Button(showAll ? "Show 3" : "Show all (\(events.visibleReceived.count))") {
                        showAll.toggle()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 8)

            if visibleEvents.isEmpty {
                Text(events.hideBuiltinEvents ? "No custom events received yet." : "No events received yet.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
            } else {
                TimelineView(.periodic(from: .now, by: 15)) { context in
                    ForEach(Array(visibleEvents.enumerated()), id: \.element.id) { idx, item in
                        if idx > 0 {
                            Divider().opacity(0.35).padding(.leading, 50)
                        }
                        receivedRow(item, now: context.date)
                    }
                }
            }

            Divider().opacity(0.35)
            footerToggle("Hide built-in events", isOn: Binding(
                get: { events.hideBuiltinEvents },
                set: { events.setHideBuiltinEvents($0) }
            ))
            Divider().opacity(0.25)
            footerToggle("Show Quick events in menu bar", isOn: Binding(
                get: { events.showQuickEvents },
                set: { events.setShowQuickEvents($0) }
            ))
        }
        .background(Color.primary.opacity(0.035), in: shape)
        .overlay(
            shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        )
    }

    private func footerToggle(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private func receivedRow(_ item: AggregatedEvent, now: Date) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Text(EventStore.compactCount(item.count))
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(.blue)
                .frame(width: 30, alignment: .trailing)

            VStack(alignment: .leading, spacing: 1.5) {
                Text(item.topic)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let payload = item.payload, !payload.isEmpty {
                    Text(payload)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

            Spacer(minLength: 6)

            Text(EventStore.compactAge(item.lastDate, relativeTo: now))
                .font(.system(size: 10.5))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 28, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func saveEvent() {
        guard canSave else { return }
        if events.addSavedEvent(
            topic: trimmedTopic,
            payload: trimmedPayload.isEmpty ? nil : trimmedPayload,
            showInMenuBar: newShowInMenuBar
        ) {
            newTopic = ""
            newPayload = ""
            addingChip = false
        }
    }
}
