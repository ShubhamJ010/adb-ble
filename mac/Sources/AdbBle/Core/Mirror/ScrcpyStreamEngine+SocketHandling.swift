import CoreMedia
import CoreVideo
import Foundation
import Network
import VideoToolbox

extension ScrcpyStreamEngine {
    func feedSocket(_ state: ConnState, data: Data, run: Int) {
        if state.kind == .control {
            let handler = onClipboard
            for text in state.deviceParser.feed(data) {
                DispatchQueue.main.async { handler?(text) }
            }
            return
        }
        if state.parser == nil {
            state.pending.append(data)
            guard let kind = Self.classifySocket(firstBytes: state.pending) else { return }
            switch kind {
            case .video:
                state.kind = .video
                let codec = Self.detectVideoCodec(handshake: state.pending)
                state.videoCodec = codec
                videoCodec = codec
                state.parser = ScrcpyStreamParser(handshakeLength: ScrcpyStreamParser.videoHandshakeLength)
            case .audio:
                state.kind = .audio
                if state.pending.count >= 4 {
                    state.audioCodecId = state.pending.withUnsafeBytes {
                        UInt32(bigEndian: $0.load(as: UInt32.self))
                    }
                }
                state.parser = ScrcpyStreamParser(handshakeLength: ScrcpyStreamParser.audioHandshakeLength)
            case .discard:
                state.kind = .discard
                state.parser = ScrcpyStreamParser(handshakeLength: ScrcpyStreamParser.audioHandshakeLength)
            case .control, .unclassified:
                break // control handled above; classify never returns unclassified
            }
        }
        guard let parser = state.parser else { return }
        let toFeed = state.pending.isEmpty ? data : { let p = state.pending; state.pending.removeAll(keepingCapacity: true); return p }()
        let packets = parser.feed(toFeed)
        if let failure = parser.failure {
            // A garbled audio socket must not kill video; a garbled video
            // socket is the stream itself.
            if state.kind == .video {
                finish(run: run, message: "Mirror stream ended: \(failure)")
            }
            return
        }
        // Startup proof is a video packet (or audio packet in audio-only mode).
        if (state.kind == .video || (currentIsAudioOnly() && state.kind == .audio)), !packets.isEmpty { touchPacket() }
        switch state.kind {
        case .video:
            for packet in packets { handle(packet, run: run) }
        case .audio:
            let onAudio = onAudio
            let onAudioConfig = onAudioConfig
            for packet in packets {
                switch packet {
                case .session:
                    break // session packets are video-only; audio ignores
                case .config(let payload):
                    if state.audioCodecId == Self.aacAudioCodecId {
                        onAudioConfig?(payload)
                    }
                case .media(let payload, _, _):
                    onAudio?(payload)
                }
            }
        case .discard, .control, .unclassified:
            break
        }
    }

    // MARK: - Decoding

    func handle(_ packet: ScrcpyPacket, run: Int) {
        switch packet {
        case .session(let width, let height):
            // New size announced ahead of the config + first frame:
            // surface it now so the panel blur/resize transition starts
            // during the encoder-restart gap, not after it.
            let size = CGSize(width: width, height: height)
            stateLock.lock()
            videoSize = size
            let handler = onVideoSize
            stateLock.unlock()
            DispatchQueue.main.async { handler?(size) }
        case .config(let annexB):
            makeSession(config: annexB, run: run)
        case .media(let annexB, let ptsUs, _):
            decode(annexB, ptsUs: ptsUs, run: run)
        }
    }

    func makeSession(config: Data, run: Int) {
        guard isCurrent(run),
              let sessionPair = Self.makeFormatAndSession(config: config, codec: videoCodec) else {
            if isCurrent(run) {
                finish(run: run, message: "Mirror stream ended: bad video config")
            }
            return
        }
        if let session {
            VTDecompressionSessionInvalidate(session)
        }
        format = sessionPair.format
        session = sessionPair.session
        let dimensions = CMVideoFormatDescriptionGetDimensions(sessionPair.format)
        stateLock.lock()
        videoSize = CGSize(width: Int(dimensions.width), height: Int(dimensions.height))
        stateLock.unlock()
    }

    /// Mac -> phone clipboard (native ⌘V paste sends paste=true so the
    /// server also presses KEYCODE_PASTE after setting the clip).
    func sendClipboard(text: String, paste: Bool) {
        sendControl(ScrcpyControlMessage.setClipboard(text: text, paste: paste))
    }

    /// Detaches the UHID keyboard in single-app mode so Android sees no
    /// hardware keyboard when the user switches back to the physical phone.
    func detachSingleAppKeyboard() {
        stateLock.lock()
        guard singleAppPackage != nil, uhidAttached, let control = controlConnection else {
            stateLock.unlock()
            return
        }
        uhidAttached = false
        stateLock.unlock()
        let emptyReport = MirrorKeyboard.hidReport(modifierByte: 0, usages: [])
        control.send(
            content: ScrcpyControlMessage.uhidInput(report: emptyReport),
            completion: .contentProcessed { _ in })
        control.send(
            content: ScrcpyControlMessage.uhidDestroy(),
            completion: .contentProcessed { _ in })
    }

    /// Sends one UHID HID report (keyboard currently held keys + modifiers).
    /// In single-app mode, attaches lazily on the first actual keystroke.
    func sendHidReport(_ report: [UInt8]) {
        stateLock.lock()
        let needsAttach = singleAppPackage != nil && !uhidAttached && controlConnection != nil
        if needsAttach { uhidAttached = true }
        let control = controlConnection
        stateLock.unlock()
        if needsAttach, let control {
            control.send(
                content: ScrcpyControlMessage.uhidCreate(
                    name: "AdbBle Keyboard",
                    descriptor: MirrorKeyboard.hidReportDescriptor),
                completion: .contentProcessed { _ in })
        }
        sendControl(ScrcpyControlMessage.uhidInput(report: report))
    }

    /// Inject-keycode event. Only Android Back/Home use this: no HID usage
    /// maps to KEYCODE_BACK/HOME (usage 74 = cursor Home, not phone Home).
    func sendKey(action: UInt8, keycode: Int, repeatCount: Int, metaState: Int32) {
        sendControl(ScrcpyControlMessage.keycode(
            action: action, keycode: keycode, repeatCount: repeatCount, metaState: metaState))
    }

    /// Re-asserts or restores the phone's physical display power mode.
    /// Single-app mode never touches the physical display the user holds.
    func setDisplayPower(on: Bool) {
        stateLock.lock()
        let singleApp = singleAppPackage != nil
        stateLock.unlock()
        guard !singleApp else { return }
        sendControl(ScrcpyControlMessage.setDisplayPower(on: on))
    }

    /// Temporarily restore or hide Android's soft keyboard while full-display
    /// mirror stays warm (e.g. soft-releasing the phone after 15 s pocketed).
    func setSoftKeyboardVisible(_ visible: Bool) {
        stateLock.lock()
        let allowed = singleAppPackage == nil && changedImeSetting && !serial.isEmpty
        let targetSerial = serial
        stateLock.unlock()
        guard allowed else { return }
        let adb = self.adb
        let value = visible ? "1" : "0"
        Task.detached(priority: .utility) {
            _ = try? await adb.shell(
                ["settings put secure show_ime_with_hard_keyboard \(value)"],
                serial: targetSerial)
        }
    }

    /// One-shot at run start: if the soft IME is already shown (latched
    /// before the UHID keyboard attached / setting flipped), dismiss it.
    /// Runs after the control socket connects (UHID create rides it):
    /// dismissing earlier races the attach and the IME can come back.
    /// The grep runs on-device: full dumpsys output would deadlock the
    /// adb pipe (reader drains only at exit; >64KB blocks the writer).
    /// Back with the IME shown is consumed by system policy to hide the
    /// IME — the app does not navigate back. Sent only while a check
    /// says shown (max 3 tries), so a hidden IME never gets a stray Back.
    func waitForControlConnection(run: Int) async -> Bool {
        await withCheckedContinuation { continuation in
            stateLock.lock()
            if generation != run || controlConnection != nil {
                stateLock.unlock()
                continuation.resume()
            } else {
                controlWaiters.append(continuation)
                stateLock.unlock()
            }
        }
        return isCurrent(run)
    }

    func dismissSoftKeyboardIfShown(run: Int) async {
        guard await waitForControlConnection(run: run), !serial.isEmpty else { return }
        for _ in 0..<3 {
            guard isCurrent(run) else { return }
            guard let shown = try? await adb.shell(
                ["dumpsys input_method | grep -m 1 mInputShown"], serial: serial),
                  shown.contains("mInputShown=true") else { return }
            _ = try? await adb.shell(["input keyevent 4"], serial: serial) // KEYCODE_BACK
            PersistentLogStore.shared.log("mirror · soft keyboard dismissed at start")
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    func sendControl(_ message: Data) {
        stateLock.lock()
        let connection = controlConnection
        stateLock.unlock()
        connection?.send(content: message, completion: .contentProcessed { _ in })
    }

    /// Decoded video pixel size, nil until the first config packet. Used by
    /// the swipe replay to convert trackpad points to video pixels.
    var videoPixelSize: CGSize? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return videoSize
    }

    /// Injects one scroll event at a normalized point (0...1, top-left
    /// origin) of the video frame. Drops the event until the control socket
    /// and the video size are known — the stream is not interactive yet.
    func sendScroll(h: Double, v: Double, atUnitPoint point: CGPoint) {
        guard h != 0 || v != 0 else { return }
        sendToPhone({ width, height, x, y in
            ScrcpyControlMessage.scroll(
                hScroll: h, vScroll: v, x: x, y: y, width: width, height: height)
        }, atUnitPoint: point)
    }

    /// Injects one finger touch event (tap = down+up, drag = down, moves,
    /// up) at a normalized point of the video frame. Same channel and
    /// pixel mapping as `sendScroll`.
    func sendTouch(
        _ action: ScrcpyControlMessage.TouchAction,
        pointerId: Int64 = ScrcpyControlMessage.genericFingerPointerId,
        atUnitPoint point: CGPoint
    ) {
        let pressure = action == .up ? 0 : ScrcpyControlMessage.fullPressure
        sendToPhone({ width, height, x, y in
            ScrcpyControlMessage.touch(
                action, pointerId: pointerId, x: x, y: y,
                width: width, height: height, pressure: pressure)
        }, atUnitPoint: point)
    }

    /// One message build with the current video pixel size and control
    /// socket. Fire and forget: a broken control socket ends the run through
    /// the video socket handler; input loss alone must not kill a live mirror.
    func sendToPhone(
        _ build: (_ width: Int, _ height: Int, _ x: Int, _ y: Int) -> Data,
        atUnitPoint point: CGPoint
    ) {
        stateLock.lock()
        let connection = controlConnection
        let size = videoSize
        stateLock.unlock()
        guard let connection, let size, size.width >= 2, size.height >= 2 else { return }
        let width = Int(size.width)
        let height = Int(size.height)
        let x = min(max(Int((point.x * size.width).rounded()), 0), width - 1)
        let y = min(max(Int((point.y * size.height).rounded()), 0), height - 1)
        connection.send(content: build(width, height, x, y), completion: .contentProcessed { _ in })
    }

    func decode(_ annexB: Data, ptsUs: UInt64, run: Int) {
        guard let session, let format, isCurrent(run) else { return }
        let avcc = Self.annexBToAVCC(annexB)
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avcc.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: avcc.count, flags: 0, blockBufferOut: &block)
        guard status == noErr, let block else { return }
        status = avcc.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(
                with: $0.baseAddress!, blockBuffer: block,
                offsetIntoDestination: 0, dataLength: avcc.count)
        }
        guard status == noErr else { return }
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: Int64(ptsUs), timescale: 1_000_000),
            decodeTimeStamp: .invalid)
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: [avcc.count], sampleBufferOut: &sample)
        guard status == noErr, let sample else { return }
        let onFrame = self.onFrame
        _ = VTDecompressionSessionDecodeFrame(
            session, sampleBuffer: sample, flags: [], infoFlagsOut: nil
        ) { [weak self] status, _, imageBuffer, _, _, _ in
            guard status == noErr, let imageBuffer, let self, self.isCurrent(run) else { return }
            DispatchQueue.main.async { onFrame?(imageBuffer) }
        }
    }

}
