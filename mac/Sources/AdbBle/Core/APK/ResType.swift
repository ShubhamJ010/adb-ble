import Compression
import Foundation

enum ResType: UInt8 {
    case reference = 0x01
    case string = 0x03
    case integer = 0x10
    case hex = 0x11
    case boolean = 0x12
    case colorArgb8 = 0x1c
    case colorRgb8 = 0x1d
    case colorArgb4 = 0x1e
    case colorRgba8 = 0x1f
}
