import Foundation

struct ShareManifest: Decodable {
    let batch: String?
    let live: Bool?
    let items: [PhoneShare]

    var isLive: Bool { live ?? false }
}
