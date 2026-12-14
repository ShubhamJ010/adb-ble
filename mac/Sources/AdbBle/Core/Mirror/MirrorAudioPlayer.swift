import AVFoundation
import Foundation

/// Plays the scrcpy audio socket: raw s16le stereo PCM at 48kHz
/// (`audio_codec=raw` — no decoder library needed on the Mac side).
/// Packets arrive realtime on the stream engine's queue; each becomes
/// one scheduled buffer, so the player node paces playback itself.
/// A backlog cap drops packets instead of letting latency grow without
/// bound when consumption stalls (e.g. output device changes).
final class MirrorAudioPlayer {
    static let sampleRate = 48000.0
    static let channels: AVAudioChannelCount = 2
    /// ~20ms packets; 25 buffered ≈ 0.5s of latency before we start dropping.
    private static let maxPendingBuffers = 25

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let queue = DispatchQueue(label: "adbble.mirror-audio")
    private var pendingCount = 0
    private var isRunning = false
    private var aacFormat: AVAudioFormat?
    private var aacConverter: AVAudioConverter?

    /// Canonical output format: float32 non-interleaved, engine converts
    /// to the actual output device rate/format on connect.
    static var outputFormat: AVAudioFormat {
        AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: channels,
            interleaved: false)!
    }

    init() {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: Self.outputFormat)
    }

    deinit {
        player.stop()
        engine.stop()
    }

    /// S16LE interleaved PCM -> deinterleaved float32 buffer. Pure and
    /// static so the conversion is unit-testable without audio hardware.
    static func pcmBuffer(fromS16Le data: Data) -> AVAudioPCMBuffer? {
        let frameCount = Int(data.count) / (2 * Int(channels))
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(frameCount)),
              let left = buffer.floatChannelData?[0],
              let right = buffer.floatChannelData?[1]
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(frameCount)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for frame in 0..<frameCount {
                let offset = frame * 4
                let leftSample = Int16(bitPattern: UInt16(base[offset]) | UInt16(base[offset + 1]) << 8)
                let rightSample = Int16(bitPattern: UInt16(base[offset + 2]) | UInt16(base[offset + 3]) << 8)
                left[frame] = Float(leftSample) / 32768.0
                right[frame] = Float(rightSample) / 32768.0
            }
        }
        return buffer
    }

    /// Configures AAC-LC decoding from scrcpy's AudioSpecificConfig packet.
    func configureAac(_ asc: Data) {
        queue.async { [weak self] in
            guard let self else { return }
            var inDesc = AudioStreamBasicDescription(
                mSampleRate: Self.sampleRate,
                mFormatID: kAudioFormatMPEG4AAC,
                mFormatFlags: 0,
                mBytesPerPacket: 0,
                mFramesPerPacket: 1024,
                mBytesPerFrame: 0,
                mChannelsPerFrame: Self.channels,
                mBitsPerChannel: 0,
                mReserved: 0
            )
            guard let format = AVAudioFormat(streamDescription: &inDesc),
                  let converter = AVAudioConverter(from: format, to: Self.outputFormat)
            else { return }
            if !asc.isEmpty {
                converter.magicCookie = asc
            }
            self.aacFormat = format
            self.aacConverter = converter
        }
    }

    /// Routes an audio payload through AAC decoding when configured, else raw PCM.
    func enqueuePacket(_ data: Data) {
        queue.async { [weak self] in
            guard let self else { return }
            if let aacFormat = self.aacFormat, let aacConverter = self.aacConverter {
                guard let buffer = Self.decodeAac(data, format: aacFormat, converter: aacConverter) else { return }
                self.scheduleBufferOnQueue(buffer)
            } else if let buffer = Self.pcmBuffer(fromS16Le: data) {
                self.scheduleBufferOnQueue(buffer)
            }
        }
    }

    private static func decodeAac(
        _ data: Data,
        format: AVAudioFormat,
        converter: AVAudioConverter
    ) -> AVAudioPCMBuffer? {
        guard !data.isEmpty else { return nil }
        let compressed = AVAudioCompressedBuffer(
            format: format,
            packetCapacity: 1,
            maximumPacketSize: data.count
        )
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            memcpy(compressed.data, base, data.count)
        }
        compressed.byteLength = UInt32(data.count)
        compressed.packetCount = 1
        compressed.packetDescriptions?[0] = AudioStreamPacketDescription(
            mStartOffset: 0,
            mVariableFramesInPacket: 0,
            mDataByteSize: UInt32(data.count)
        )
        guard let pcm = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: 1024) else {
            return nil
        }
        var consumed = false
        var error: NSError?
        let status = converter.convert(to: pcm, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return compressed
        }
        guard error == nil, status != .error, pcm.frameLength > 0 else { return nil }
        return pcm
    }

    /// Engine-queue safe: scheduling and counters are serialized here.
    func enqueue(_ data: Data) {
        guard let buffer = Self.pcmBuffer(fromS16Le: data) else { return }
        queue.async { [weak self] in
            self?.scheduleBufferOnQueue(buffer)
        }
    }

    private func scheduleBufferOnQueue(_ buffer: AVAudioPCMBuffer) {
        if !isRunning {
            do {
                try engine.start()
                player.play()
                isRunning = true
            } catch {
                // No usable output device: audio stays silent, video
                // is unaffected. Retried on the next packet.
                return
            }
        }
        guard pendingCount < Self.maxPendingBuffers else { return }
        pendingCount += 1
        player.scheduleBuffer(buffer, completionHandler: { [weak self] in
            self?.queue.async { self?.pendingCount = max(0, (self?.pendingCount ?? 1) - 1) }
        })
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.player.stop()
            self.engine.stop()
            self.pendingCount = 0
            self.isRunning = false
            self.aacFormat = nil
            self.aacConverter = nil
        }
    }
}
