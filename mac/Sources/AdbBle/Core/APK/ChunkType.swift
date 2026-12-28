import Compression
import Foundation

enum ChunkType {
    static let stringPool: UInt16 = 0x0001
    static let resourceMap: UInt16 = 0x0180
    static let xmlStartElement: UInt16 = 0x0102
    static let xmlEndElement: UInt16 = 0x0103
    static let table: UInt16 = 0x0002
    static let tablePackage: UInt16 = 0x0200
    static let tableType: UInt16 = 0x0201
}
