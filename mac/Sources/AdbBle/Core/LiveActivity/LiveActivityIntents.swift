import AppIntents
import Foundation

/// Action handlers registered by the main app at launch. This file is
/// compiled into both the app and the widget extension (the extension needs
/// the intent types to build its buttons); the handlers only exist in the
/// app process. A `LiveActivityIntent` runs in the app process, so the
/// buttons reach `AppModel` without bringing the app to the foreground.
@available(macOS 27.3, *)
enum LiveActivityActionHandler {
    nonisolated(unsafe) static var onCallAction: ((String) -> Void)?
    nonisolated(unsafe) static var onTransferAction: ((String) -> Void)?
}

@available(macOS 27.3, *)
struct CallActionIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Call Action"
    static var description = IntentDescription("Answer, decline, or end the phone call")

    /// "accept" | "reject" (reject also ends an active call, as in the pill)
    @Parameter(title: "Action")
    var action: String

    init() {}
    init(action: String) { self.action = action }

    func perform() async throws -> some IntentResult {
        await MainActor.run { LiveActivityActionHandler.onCallAction?(action) }
        return .result()
    }
}

@available(macOS 27.3, *)
struct TransferActionIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Transfer Action"
    static var description = IntentDescription("Cancel, accept, reject, retry, install, reveal or dismiss the transfer")

    /// cancel | accept | reject | retry | install | finder | dismiss
    @Parameter(title: "Action")
    var action: String

    init() {}
    init(action: String) { self.action = action }

    func perform() async throws -> some IntentResult {
        await MainActor.run { LiveActivityActionHandler.onTransferAction?(action) }
        return .result()
    }
}
