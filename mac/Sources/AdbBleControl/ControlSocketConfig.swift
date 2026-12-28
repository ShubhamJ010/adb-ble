import Darwin
import Foundation

public enum ControlSocketConfig {
    /// Must match the app version trio (AndroidManifest/Info.plist/SetupConfig);
    /// `scripts/check-version.sh` enforces it so the schema can never drift.
    public static let schemaVersion = "0.1.1"
    public static let maxPayloadBytes = 64 * 1024

    /// Exit codes: 0 ok, 1 command/validation error, 2 control disabled or app
    /// unreachable, 3 phone BLE link disconnected.
    public static let exitCodes: [Int32: String] = [
        0: "ok",
        1: "command_error",
        2: "disabled_or_unreachable",
        3: "ble_disconnected"
    ]

    /// Single source for the agent setup prompt (Settings UI copy + CLI `prompt`).
    public static let cavemanPrompt = """
    Use `adbble` CLI (auto JSON when piped, or `--json`) to control paired Android via AdbBle.app.
    Setup if missing (never use sudo):
    1. Link CLI: `mkdir -p ~/.local/bin && ln -sf /Applications/AdbBle.app/Contents/Helpers/adbble ~/.local/bin/adbble`
    2. Check socket `0600`: `stat -f '%OLp' "$HOME/Library/Application Support/AdbBle/control.sock"` (if missing, ask user to toggle Local Agent Control ON in AdbBle Settings -> AI Agentic).
    3. Install global skill + symlink active agent dirs (~/.claude, ~/.codex, ~/.cursor, ~/.gemini/antigravity): `mkdir -p ~/.agents/skills/adbble && ln -sf /Applications/AdbBle.app/Contents/Resources/SKILL.md ~/.agents/skills/adbble/SKILL.md`, then `ln -sfn ~/.agents/skills/adbble <dir>/skills/adbble` only where `<dir>` exists.
    Use: `adbble adb connect` -> get `serial` -> `adb -s <serial> ...`. Run `adbble doctor` to verify setup, `adbble --help` or `adbble schema` for all commands.
    Phone app setup/update/reinstall: `adbble --setup [--intent add|update|reinstall] [--serial S] [--pair ADDR --code CODE] [--connect ADDR] [--shizuku]` (default add; reinstall needs --yes); it guides with `next[]` when the phone needs connection or debugging approval.
    Shizuku (wireless ADB wake): `adbble shizuku [--serial S]` installs the recommended thedjchi fork when missing and starts it over ADB; results include `next[]` for manual phone steps.
    Download found files: `adbble files download <phone-path...>` (dest defaults to ~/Downloads; `--waiting` pulls a phone Share Sheet batch). `adbble files upload <path...> --wait` waits for the transfer to finish.
    """

    public static var directoryURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AdbBle", isDirectory: true)
    }

    public static var socketURL: URL {
        directoryURL.appendingPathComponent("control.sock")
    }
}
