import AdbBleControl
import Darwin
import Foundation

struct ParsedCLI {
    let args: [String]
    let format: OutputFormat
    let dryRun: Bool
    let yes: Bool
    let wait: Bool
    let force: Bool
    let quiet: Bool
    let idempotencyKey: String?
    /// First invalid `--format` value, if any (validated in `main`).
    let invalidFormat: String?
}
