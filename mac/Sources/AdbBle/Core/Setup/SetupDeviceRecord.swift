import Foundation
import Observation

struct SetupDeviceRecord: Codable, Identifiable, Equatable, Hashable {
    /// Stable identifier for the phone: hardware serial (`ro.serialno` /
    /// `android_id`) so port, IP, and USB/Wi-Fi changes keep one entry.
    /// Legacy records fall back to the host part of `serial` until upgraded.
    let identity: String
    /// Last ADB address. The port changes, so Settings does not show it.
    var serial: String
    var name: String
    var model: String
    var pairedAt: Date

    var id: String { identity }

    /// Matches an attached device by hardware ID, or by host for legacy records
    /// that were saved before hardware IDs were stored.
    func matches(_ device: AdbDevice) -> Bool {
        if identity == device.identity { return true }
        let isLegacyHostKey = identity == AdbDevice.identity(forSerial: serial)
        return isLegacyHostKey && identity == AdbDevice.identity(forSerial: device.serial)
    }

    enum CodingKeys: String, CodingKey {
        case identity, serial, name, model, pairedAt
    }

    init(identity: String, serial: String, name: String, model: String, pairedAt: Date) {
        self.identity = identity
        self.serial = serial
        self.name = name
        self.model = model
        self.pairedAt = pairedAt
    }

    /// Records saved before `identity` existed stored only the serial. Deriving
    /// the key here lets the load merge collapse duplicate ports into one phone.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let serial = try container.decode(String.self, forKey: .serial)
        self.serial = serial
        self.name = try container.decode(String.self, forKey: .name)
        self.model = try container.decode(String.self, forKey: .model)
        self.pairedAt = try container.decode(Date.self, forKey: .pairedAt)
        self.identity = try container.decodeIfPresent(String.self, forKey: .identity)
            ?? AdbDevice.identity(forSerial: serial)
    }
}
