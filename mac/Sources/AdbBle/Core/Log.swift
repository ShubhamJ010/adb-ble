import Foundation

/// One timestamped line in the in-app log.
struct LogEntry: Identifiable {
    let id = UUID()
    let time: Date
    let text: String

    /// `12:03:44`, stable formatter shared by every entry.
    var timeText: String {
        Self.formatter.string(from: time)
    }

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
}
