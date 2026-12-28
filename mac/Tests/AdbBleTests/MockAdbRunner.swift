import XCTest
@testable import AdbBle

final class MockAdbRunner: AdbRunning {
    var hasExecutable = true
    var serverRunning = false
    var devicesToList: [AdbDevice] = []
    var hardwareIds: [String: String] = [:]
    var connectError: Error?
    var pairError: Error?
    var installError: Error?
    var uninstallError: Error?
    var readySerials: Set<String> = []
    var installedPackages: Set<String> = []
    var shellOutputs: [String: String] = [:]
    var shellFallbackOutput = ""
    var shellErrorForCommand: ((_ cmd: [String]) -> Error?)?

    var shellCommands: [[String]] = []
    var connectedAddresses: [String] = []
    var disconnectedEndpoints: [Endpoint] = []
    var pairCalls: [(address: String, code: String)] = []
    var installedPaths: [(path: String, serial: String)] = []
    var uninstalledPackages: [(package: String, serial: String)] = []
    var killServerCount = 0

    func pair(endpoint: Endpoint, code: String) async throws -> String {
        pairCalls.append((endpoint.address, code))
        if let pairError { throw pairError }
        return "Successfully paired"
    }

    func connect(to endpoint: Endpoint) async throws -> String {
        connectedAddresses.append(endpoint.address)
        if let connectError { throw connectError }
        return "connected to \(endpoint.address)"
    }

    func disconnect(_ endpoint: Endpoint) async throws -> String {
        disconnectedEndpoints.append(endpoint)
        return "disconnected \(endpoint.address)"
    }

    func isReady(serial: String) async -> Bool { readySerials.contains(serial) }
    func killServer() async { killServerCount += 1 }
    func killServerSync() { killServerCount += 1 }
    func getConnectedEndpoints() async -> [Endpoint] {
        readySerials.compactMap { Endpoint(address: $0) }
    }
    func trackDevices(onChange: @escaping @Sendable ([Endpoint]) -> Void) -> Task<Void, Never> { Task {} }
    func isServerRunning() async -> Bool { serverRunning }
    func listDevices() async -> [AdbDevice] { devicesToList }
    func hardwareIdentifier(serial: String) async -> String? { hardwareIds[serial] }
    func isPackageInstalled(_ package: String, serial: String) async -> Bool {
        installedPackages.contains(package)
    }
    func installApp(atPath path: String, serial: String) async throws -> String {
        installedPaths.append((path, serial))
        if let installError { throw installError }
        return "Success"
    }
    func uninstallApp(_ package: String, serial: String) async throws -> String {
        uninstalledPackages.append((package, serial))
        if let uninstallError { throw uninstallError }
        return "Success"
    }

    func push(local: String, remote: String, serial: String) async throws -> String { "pushed" }
    func reverse(remote: String, localPort: Int, serial: String) async throws -> String { "" }
    func removeReverse(remote: String, serial: String) async throws -> String { "" }

    func shell(_ command: [String], serial: String) async throws -> String {
        shellCommands.append(command)
        if let err = shellErrorForCommand?(command) { throw err }
        return shellOutputs[command.joined(separator: " ")] ?? shellFallbackOutput
    }

    var screenshotResult: Result<Data, Error> = .success(Data())
    var screenshotSerials: [String] = []

    func screenshot(serial: String) async throws -> Data {
        screenshotSerials.append(serial)
        return try screenshotResult.get()
    }
}
