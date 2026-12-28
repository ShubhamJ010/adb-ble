import Foundation
import Observation

struct SetupCLIResult: Codable, Equatable {
    struct Device: Codable, Equatable {
        let serial: String
        let name: String
        let model: String
        let identity: String
        let registered: Bool
    }

    let completed: Bool
    let step: String
    let intent: String
    let device: Device?
    let installed: Bool
    let versionCode: Int
    let versionName: String
    let permissionsFailed: [String]
    let preferences: [String: String]
    let warnings: [String]
    let message: String
    let next: [String]
    let shizuku: ShizukuSetupResult?
}
