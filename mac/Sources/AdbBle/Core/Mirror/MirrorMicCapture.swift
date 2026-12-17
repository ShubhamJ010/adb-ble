import AVFoundation
import Foundation

/// Captures the Mac microphone while mirroring with mic forwarding on and
/// produces raw s16le stereo 48 kHz PCM frames for the phone injector.
///
/// Uses an `AVAudioEngine` input tap plus `AVAudioConverter` (format and
/// sample-rate conversion) so any Mac input device (mono or stereo,
/// 44.1/48/96 kHz) arrives at the phone in the one format its AudioPolicy
/// mix expects.
final class MirrorMicCapture {
    static let sampleRate = 48000.0
    static let channels: AVAudioChannelCount = 2
    static let bytesPerFrame = 4

    private let queue = DispatchQueue(label: "adbble.mirror-mic", qos: .userInitiated)
    private var engine: AVAudioEngine?
    private var configObserver: NSObjectProtocol?
    private var restartWork: DispatchWorkItem?
    private var run = 0
    private var onPCM: ((Data) -> Void)?
    private var onLevel: ((Double) -> Void)?
    private var onReady: (() -> Void)?
    private var onError: ((String) -> Void)?
    private var lastLevelReportTime: CFAbsoluteTime = 0

    /// Target: interleaved signed 16-bit stereo at 48 kHz.
    static var targetFormat: AVAudioFormat {
        AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: sampleRate,
            channels: channels,
            interleaved: true)!
    }

    /// Mic tunnel frame: BE u32 byte count + PCM payload.
    static func frame(_ pcm: Data) -> Data {
        guard !pcm.isEmpty else { return Data() }
        var data = Data(capacity: 4 + pcm.count)
        var length = UInt32(clamping: pcm.count).bigEndian
        withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
        data.append(pcm)
        return data
    }

    /// Builds the converter for one input hardware format. Mono is mapped to
    /// both stereo channels; multichannel takes channels 0 and 1.
    static func makeConverter(from input: AVAudioFormat) -> AVAudioConverter? {
        guard input.sampleRate > 0, input.channelCount > 0,
              let converter = AVAudioConverter(from: input, to: targetFormat) else {
            return nil
        }
        if input.channelCount == 1 {
            converter.channelMap = [NSNumber(value: 0), NSNumber(value: 0)]
        } else {
            converter.channelMap = [NSNumber(value: 0), NSNumber(value: 1)]
        }
        return converter
    }

    private static func copyBuffer(_ source: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let frames = source.frameLength
        guard frames > 0,
              let copy = AVAudioPCMBuffer(pcmFormat: source.format, frameCapacity: frames) else {
            return nil
        }
        copy.frameLength = frames
        let srcList = UnsafeMutableAudioBufferListPointer(source.mutableAudioBufferList)
        let dstList = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        guard srcList.count == dstList.count else { return nil }
        for index in 0..<srcList.count {
            let bytes = min(Int(srcList[index].mDataByteSize), Int(dstList[index].mDataByteSize))
            if let src = srcList[index].mData, let dst = dstList[index].mData, bytes > 0 {
                memcpy(dst, src, bytes)
                dstList[index].mDataByteSize = UInt32(bytes)
            }
        }
        return copy
    }

    /// Converts one tapped buffer to interleaved s16le stereo 48 kHz PCM.
    /// Pure enough to unit-test without audio hardware.
    static func convert(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter) -> Data? {
        guard buffer.frameLength > 0 else { return nil }
        let ratio = sampleRate / max(buffer.format.sampleRate, 1)
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
        guard let out = AVAudioPCMBuffer(
            pcmFormat: targetFormat, frameCapacity: max(1, capacity)) else {
            return nil
        }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard error == nil, status != .error, out.frameLength > 0 else { return nil }
        let list = out.audioBufferList.pointee
        guard let base = list.mBuffers.mData else { return nil }
        let byteCount = Int(out.frameLength) * bytesPerFrame
        guard byteCount <= Int(list.mBuffers.mDataByteSize) else { return nil }
        return Data(bytes: base, count: byteCount)
    }

    /// Computes a perceptual 0...1 audio level from interleaved s16le PCM.
    static func normalizedLevel(fromS16Le pcm: Data) -> Double {
        let sampleCount = pcm.count / 2
        guard sampleCount > 0 else { return 0 }
        var sumSquares = 0.0
        pcm.withUnsafeBytes { raw in
            for index in 0..<sampleCount {
                let sample = Int16(littleEndian: raw.loadUnaligned(
                    fromByteOffset: index * 2, as: Int16.self))
                let normalized = Double(sample) / 32768.0
                sumSquares += normalized * normalized
            }
        }
        let rms = sqrt(sumSquares / Double(sampleCount))
        // Perceptual curve: ~-48 dBFS noise floor -> 0, ~-6 dBFS speech peak -> 1.
        let db = 20.0 * log10(max(rms, 1e-5))
        return min(1.0, max(0.0, (db + 48.0) / 42.0))
    }

    /// Starts capturing into `onPCM`. Permission is requested on macOS first;
    /// `onReady` fires once `AVAudioEngine` is running; any failure goes to
    /// `onError` and never affects the mirror itself.
    func start(
        onPCM: @escaping (Data) -> Void,
        onLevel: ((Double) -> Void)? = nil,
        onReady: (() -> Void)? = nil,
        onError: @escaping (String) -> Void
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            self.run &+= 1
            let token = self.run
            self.onPCM = onPCM
            self.onLevel = onLevel
            self.onReady = onReady
            self.onError = onError
            self.lastLevelReportTime = 0
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized:
                self.begin(token: token)
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                    self?.queue.async { [weak self] in
                        guard let self, self.run == token else { return }
                        if granted {
                            self.begin(token: token)
                        } else {
                            self.fail(
                                token: token,
                                message: "Microphone access denied — allow AdbBle in "
                                    + "System Settings > Privacy & Security > Microphone")
                        }
                    }
                }
            default:
                self.fail(
                    token: token,
                    message: "Microphone unavailable — allow AdbBle in "
                        + "System Settings > Privacy & Security > Microphone")
            }
        }
    }

    private func begin(token: Int) {
        guard run == token, engine == nil else { return }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard let converter = Self.makeConverter(from: inputFormat) else {
            fail(token: token, message: "No usable Mac microphone input device")
            return
        }
        let sink = onPCM
        let levelSink = onLevel
        input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            // Copy out of CoreAudio's real-time callback so conversion, locks,
            // and network sends never block the audio IO thread.
            guard let copied = Self.copyBuffer(buffer) else { return }
            self?.queue.async { [weak self] in
                guard let self, self.run == token else { return }
                if let pcm = Self.convert(copied, converter: converter), !pcm.isEmpty {
                    sink?(pcm)
                    if let levelSink {
                        let now = CFAbsoluteTimeGetCurrent()
                        if now - self.lastLevelReportTime >= 0.033 {
                            self.lastLevelReportTime = now
                            levelSink(Self.normalizedLevel(fromS16Le: pcm))
                        }
                    }
                }
            }
        }
        engine.prepare()
        do {
            try engine.start()
            self.engine = engine
            let ready = onReady
            onReady = nil
            ready?()
            configObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: nil
            ) { [weak self] _ in
                self?.queue.async { [weak self] in
                    self?.handleConfigurationChange(token: token)
                }
            }
        } catch {
            input.removeTap(onBus: 0)
            fail(token: token, message: "Microphone failed to start: \(error.localizedDescription)")
        }
    }

    /// AVAudioEngine stops when the Mac audio route or hardware format changes.
    /// Rebuild the engine and tap so the Mac mic keeps feeding the phone.
    private func handleConfigurationChange(token: Int) {
        guard run == token, engine != nil else { return }
        restartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.run == token, let old = self.engine else { return }
            if let observer = self.configObserver {
                NotificationCenter.default.removeObserver(observer)
                self.configObserver = nil
            }
            old.inputNode.removeTap(onBus: 0)
            old.stop()
            self.engine = nil
            PersistentLogStore.shared.log("mirror · mic restart after audio route change")
            self.begin(token: token)
        }
        restartWork = work
        queue.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private func fail(token: Int, message: String) {
        guard run == token else { return }
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
        let handler = onError
        onError = nil
        onReady = nil
        onLevel = nil
        onPCM = nil
        handler?(message)
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.run &+= 1
            self.restartWork?.cancel()
            self.restartWork = nil
            if let observer = self.configObserver {
                NotificationCenter.default.removeObserver(observer)
                self.configObserver = nil
            }
            if let engine = self.engine {
                engine.inputNode.removeTap(onBus: 0)
                engine.stop()
                self.engine = nil
            }
            self.onPCM = nil
            self.onLevel = nil
            self.onReady = nil
            self.onError = nil
        }
    }
}
