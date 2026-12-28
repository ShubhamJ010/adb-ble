import Foundation

struct PhoneShare: Decodable, Identifiable, Equatable {
    let id: String
    let name: String
    let size: Int64
    let mime: String
}
