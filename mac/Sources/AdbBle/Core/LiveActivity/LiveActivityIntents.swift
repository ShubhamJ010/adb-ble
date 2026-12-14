import AppIntents
import Foundation

/// Action handlers registered by the main app at launch. This file is
/// compiled into both the app and the widget extension (the extension needs
/// the intent types to build its buttons); the handlers only exist in the
/// app process, where `AppModel` lives. When the system runs a
/// `LiveActivityIntent` it executes in the app process.
enum LiveActivityActionHandler {
    @MainActor static var onCallAction: ((String) -> Void)?
    @MainActor static var onTransferAction: ((String) -> Void)?
}

struct CallActionIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Call Action"
    static var description = IntentDescription("Answer or end the phone call")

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
