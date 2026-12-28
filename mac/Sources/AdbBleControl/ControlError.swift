import Darwin
import Foundation

public struct ControlError: Codable, Sendable {
    public let code: String
    public let message: String
    public let exitCode: Int32
    /// True when retrying the same call can succeed without user intervention
    /// (transient link/app errors); false means fix the cause first.
    public let retryable: Bool
    /// Recovery next step for the agent, derived from `code` when not given.
    public let hint: String?

    static let retryableCodes: Set<String> = [
        "ble_disconnected", "app_unreachable", "app_terminating",
        "fetch_port_failed", "adb_connect_failed", "mount_failed", "socket_error",
        "transfer_timeout"
    ]

    static let hintsByCode: [String: String] = [
        "ble_disconnected": "Run 'adbble status'; reconnect the phone in AdbBle, then retry (retryable).",
        "disabled": "Ask the user to enable Local Agent Control in AdbBle Settings -> AI Agentic.",
        "control_disabled": "Ask the user to launch AdbBle and enable Local Agent Control in Settings -> AI Agentic.",
        "app_unreachable": "Ensure AdbBle is running and Local Agent Control is on, then retry (retryable).",
        "app_terminating": "Relaunch AdbBle, then retry (retryable).",
        "confirmation_required": "Retry with --yes to confirm this destructive command.",
        "invalid_params": "Run 'adbble schema <method>' for typed params, fix the named param, then retry.",
        "file_not_found": "Check the path with 'adbble files list <dir>' or 'adbble files find <name>', then retry.",
        "file_exists": "Pick a different dest or retry with --force to overwrite.",
        "idempotency_conflict": "Retry with a new --idempotency-key for the changed params.",
        "wifi_ip_missing": "Connect Mac and Android to the same Wi-Fi, keep AdbBle open, then retry.",
        "unknown_method": "Run 'adbble schema' for available methods.",
        "unknown_command": "Run 'adbble --help' for available commands.",
        "fs_unreachable": "Keep the Android on this Wi-Fi with AdbBle open, then retry (retryable).",
        "fs_permission": "Ask the user to grant All files access to AdbBle on the Android.",
        "transfer_busy": "Wait for the current transfer to settle (poll 'adbble status'), then retry (retryable).",
        "transfer_failed": "See the transfer pill / 'adbble logs' for the cause; fix it, then retry the send.",
        "transfer_timeout": "Poll 'adbble status' for transfer.phase; retry the command once it settles (retryable).",
        "adb_busy": "Wait for the current ADB operation to settle (poll 'adbble status'), then retry (retryable).",
        "fs_error": "Run 'adbble doctor' and 'adbble logs' for the cause; fix it, then retry.",
        "invalid_request": "Send one JSON object per line with id/method/params; run 'adbble schema' for the contract.",
        "missing_path": "Pass the required path argument (see 'adbble schema <method>').",
        "missing_paths": "Pass at least one path argument (see 'adbble schema <method>').",
        "partial_failure": "Successes listed in result are done — keep them and retry only the paths in result.errors (with --force if file_exists).",
        "screen_locked": "Ask the user to unlock the Mac screen, then retry.",
        "encode_error": "Retry the command; if it repeats, report it with 'adbble logs'.",
        "write_error": "Ensure AdbBle is running and Local Agent Control is on, then retry (retryable).",
        "invalid_response": "Ensure AdbBle is running and Local Agent Control is on, then retry (retryable).",
        "fetch_port_failed": "Keep AdbBle open with BLE connected on the same Wi-Fi, then retry (retryable).",
        "adb_connect_failed": "Run 'adbble status'; use 'adbble adb connect' to re-establish wireless ADB, then retry (retryable).",
        "mount_failed": "Run 'adbble doctor'; keep BLE connected and the phone on this Wi-Fi, then retry (retryable).",
        "socket_error": "Ensure AdbBle is running and Local Agent Control is on, then retry (retryable).",
        "window_unavailable": "Update AdbBle; this build has no mirror window.",
        "adb_missing": "Install Android platform-tools or set $ADB, then retry.",
        "no_device": "Connect the phone with USB debugging on (or --connect <ip:port>), approve the prompt, then rerun 'adbble --setup'.",
        "device_unauthorized": "Approve the debugging prompt on the phone, then rerun 'adbble --setup'.",
        "device_offline": "Reconnect USB or wireless ADB, then rerun 'adbble --setup'.",
        "device_not_found": "Run 'adb devices -l' to check attached serials, then retry with a valid --serial <serial>.",
        "already_setup": "Use 'adbble --setup --intent update' (keeps data) or 'adbble --setup --intent reinstall --yes' (fresh).",
        "multiple_devices": "Pass --serial <serial> (from 'adb devices -l') to choose the phone, then retry.",
        "apk_missing": "Run 'make android', then 'make install'; then retry 'adbble --setup'.",
        "bad_signature": "Rebuild the bundled APK with the pinned release key: 'make android', then 'make install'.",
        "install_failed": "Check the phone connection and debugging approval, then retry 'adbble --setup'.",
        "signature_mismatch": "Run 'adbble --setup --intent reinstall --yes' to replace the differently signed app.",
        "pair_failed": "Check the pairing IP:port and 6-digit code on the phone's Wireless debugging screen, then retry.",
        "connect_failed": "Check the Wireless debugging IP:port and that phone and Mac share Wi-Fi, then retry.",
        "pair_token_failed": "Check the phone connection, then retry 'adbble --setup'.",
        "setup_failed": "Run 'adbble --setup' again; check 'adbble status' and 'adbble logs' for the cause.",
        "shizuku_download_failed": "Check the internet connection, then retry 'adbble shizuku'; or download the latest APK from thedjchi/Shizuku and install it over ADB.",
        "shizuku_install_failed": "Uninstall any other Shizuku build on the phone for moe.shizuku.privileged.api, then retry 'adbble shizuku'."
    ]

    public init(code: String, message: String, exitCode: Int32 = 1, retryable: Bool? = nil, hint: String? = nil) {
        self.code = code
        self.message = message
        self.exitCode = exitCode
        self.retryable = retryable ?? Self.retryableCodes.contains(code)
        self.hint = hint ?? Self.hintsByCode[code]
    }
}
