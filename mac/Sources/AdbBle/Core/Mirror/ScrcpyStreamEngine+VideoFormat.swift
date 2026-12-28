import CoreMedia
import CoreVideo
import Foundation
import Network
import VideoToolbox

extension ScrcpyStreamEngine {
    static func makeFormatAndSession(
        config: Data,
        codec: VideoCodec = .h264
    ) -> (format: CMVideoFormatDescription, session: VTDecompressionSession)? {
        // Ranges into `config`, no per-NAL copies: parameter-set pointers
        // address straight into the original buffer during this sync call.
        let nals = annexBNALRanges(config)
        var format: CMVideoFormatDescription?
        var status: OSStatus = -1
        switch codec {
        case .h264:
            guard let sps = nals.first(where: { (config[$0.lowerBound] & 0x1F) == 7 }),
                  let pps = nals.first(where: { (config[$0.lowerBound] & 0x1F) == 8 })
            else { return nil }
            config.withUnsafeBytes { raw in
                let base = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                let pointers = [
                    base.advanced(by: sps.lowerBound),
                    base.advanced(by: pps.lowerBound),
                ]
                status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
                    parameterSetSizes: [sps.count, pps.count],
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &format)
            }
        case .h265:
            guard let vps = nals.first(where: { ((config[$0.lowerBound] >> 1) & 0x3F) == 32 }),
                  let sps = nals.first(where: { ((config[$0.lowerBound] >> 1) & 0x3F) == 33 }),
                  let pps = nals.first(where: { ((config[$0.lowerBound] >> 1) & 0x3F) == 34 })
            else { return nil }
            config.withUnsafeBytes { raw in
                let base = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                let pointers = [
                    base.advanced(by: vps.lowerBound),
                    base.advanced(by: sps.lowerBound),
                    base.advanced(by: pps.lowerBound),
                ]
                status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 3,
                    parameterSetPointers: pointers,
                    parameterSetSizes: [vps.count, sps.count, pps.count],
                    nalUnitHeaderLength: 4,
                    extensions: nil,
                    formatDescriptionOut: &format)
            }
        }
        guard status == noErr, let format else { return nil }
        var session: VTDecompressionSession?
        status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: format,
            decoderSpecification: nil,
            imageBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ] as CFDictionary,
            decompressionSessionOut: &session)
        guard status == noErr, let session else { return nil }
        return (format, session)
    }

    /// Annex-B NAL ranges (start codes excluded), no copies made.
    static func annexBNALRanges(_ data: Data) -> [Range<Data.Index>] {
        var ranges: [Range<Data.Index>] = []
        var start = data.startIndex
        var i = data.startIndex
        while i + 4 <= data.endIndex {
            if data[i] == 0, data[i + 1] == 0, data[i + 2] == 0, data[i + 3] == 1 {
                if i > start { ranges.append(start..<i) }
                start = i + 4
                i += 4
            } else {
                i += 1
            }
        }
        if start < data.endIndex { ranges.append(start..<data.endIndex) }
        return ranges
    }

    /// Annex-B access unit to AVCC (4-byte length-prefixed NALs). The one
    /// copy is into the output buffer, sized upfront.
    static func annexBToAVCC(_ payload: Data) -> Data {
        let ranges = annexBNALRanges(payload)
        var out = Data()
        out.reserveCapacity(payload.count + ranges.count * 4)
        for range in ranges {
            var length = UInt32(range.count).bigEndian
            withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
            out.append(contentsOf: payload[range])
        }
        return out
    }
}
