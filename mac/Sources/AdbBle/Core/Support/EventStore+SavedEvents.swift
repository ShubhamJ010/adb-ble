import AdbBleControl
import Foundation

extension EventStore {
    var menuBarEvents: [SavedEvent] {
        savedEvents.filter(\.showInMenuBar)
    }

    var visibleReceived: [AggregatedEvent] {
        hideBuiltinEvents
            ? aggregatedReceived.filter { !$0.isSystem }
            : aggregatedReceived
    }

    func setShowQuickEvents(_ show: Bool) {
        guard show != showQuickEvents else { return }
        showQuickEvents = show
        defaults.set(show, forKey: Keys.eventBridgeShowQuickEvents)
    }

    func setHideBuiltinEvents(_ hide: Bool) {
        guard hide != hideBuiltinEvents else { return }
        hideBuiltinEvents = hide
        defaults.set(hide, forKey: Keys.eventBridgeHideBuiltinEvents)
    }

    @discardableResult
    func addSavedEvent(topic rawTopic: String, payload rawPayload: String? = nil, showInMenuBar: Bool = false) -> Bool {
        let trimmedTopic = rawTopic.trimmingCharacters(in: .whitespacesAndNewlines)
        guard EventBridgeContract.isValidTopic(trimmedTopic) else { return false }
        let trimmedPayload = rawPayload?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedPayload = (trimmedPayload?.isEmpty == false) ? trimmedPayload : nil
        if let payload = normalizedPayload, payload.utf8.count > EventBridgeContract.maxPayloadBytes {
            return false
        }
        if let idx = savedEvents.firstIndex(where: { $0.topic == trimmedTopic }) {
            var updated = savedEvents[idx]
            updated.payload = normalizedPayload ?? updated.payload
            if showInMenuBar { updated.showInMenuBar = true }
            savedEvents[idx] = updated
            persistSavedEvents()
            return true
        }
        guard savedEvents.count < Self.maxSavedEvents else { return false }
        savedEvents.append(SavedEvent(
            topic: trimmedTopic,
            payload: normalizedPayload,
            showInMenuBar: showInMenuBar
        ))
        persistSavedEvents()
        return true
    }

    func setSavedEventInMenuBar(topic: String, show: Bool) {
        guard let idx = savedEvents.firstIndex(where: { $0.topic == topic }) else { return }
        guard savedEvents[idx].showInMenuBar != show else { return }
        savedEvents[idx].showInMenuBar = show
        persistSavedEvents()
    }

    func removeSavedEvent(topic: String) {
        savedEvents.removeAll { $0.topic == topic }
        persistSavedEvents()
    }

    func persistSavedEvents() {
        if let data = try? JSONEncoder().encode(savedEvents) {
            defaults.set(data, forKey: Keys.eventBridgeSavedEvents)
        }
    }

    static func compactAge(_ date: Date, relativeTo now: Date = Date()) -> String {
        let secs = max(0, Int(now.timeIntervalSince(date)))
        if secs < 5 { return "now" }
        if secs < 60 { return "\(secs)s" }
        let mins = secs / 60
        if mins < 60 { return "\(mins)m" }
        let hours = mins / 60
        if hours < 24 { return "\(hours)h" }
        return "\(hours / 24)d"
    }

    static func compactCount(_ count: Int) -> String {
        if count >= 1_000_000 {
            let value = Double(count) / 1_000_000
            return value.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(value))M" : String(format: "%.1fM", value)
        }
        if count >= 1_000 {
            let value = Double(count) / 1_000
            return value.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(value))K" : String(format: "%.1fK", value)
        }
        return "\(count)"
    }
}
