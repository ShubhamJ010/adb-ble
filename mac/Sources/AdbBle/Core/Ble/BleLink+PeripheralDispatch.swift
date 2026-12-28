import AppKit
import CoreBluetooth
import Foundation

extension BleLink {
    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard peripheral.identifier == activePeripheral?.identifier,
              peripheral.state == .connected,
              invalidatedServices.contains(where: { $0.uuid == BleProtocol.clipboardService })
        else { return }
        // Android's Bluetooth stack emits Service Changed [0x0001;0xffff] when
        // another GATT service changes, which wipes CoreBluetooth's cached
        // characteristics. Rediscover on the live link instead of timing out.
        PersistentLogStore.shared.log("ble services modified · rediscovering")
        stopKeepalive()
        clearDiscoveredCharacteristics()
        beginDiscovery(peripheral)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        PersistentLogStore.shared.log(
            "ble services · \(peripheral.services?.count ?? 0) · \(error?.localizedDescription ?? "ok")"
        )
        guard let services = peripheral.services, error == nil else {
            invalidateDeadLink(reason: "discover services error")
            failAllPendingQueues(with: error ?? BleError.serviceNotFound)
            return
        }

        for service in services where service.uuid == BleProtocol.clipboardService {
            peripheral.discoverCharacteristics([
                BleProtocol.charClipLatest,
                BleProtocol.charClipWrite,
                BleProtocol.charAdbControl,
                BleProtocol.charClipImage,
                BleProtocol.charNotifForward,
                BleProtocol.charTelemetry,
            ], for: service)
            return
        }

        invalidateDeadLink(reason: "clipboard service not found")
        failAllPendingQueues(with: BleError.serviceNotFound)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        PersistentLogStore.shared.log(
            "ble chars · \(service.characteristics?.count ?? 0) · \(error?.localizedDescription ?? "ok")"
        )
        guard let chars = service.characteristics, error == nil else {
            invalidateDeadLink(reason: "discover characteristics error")
            failAllPendingQueues(with: error ?? BleError.characteristicNotFound)
            return
        }

        for char in chars {
            if char.uuid == BleProtocol.charClipLatest {
                charLatest = char
            } else if char.uuid == BleProtocol.charClipWrite {
                charWrite = char
            } else if char.uuid == BleProtocol.charAdbControl {
                charControl = char
            } else if char.uuid == BleProtocol.charClipImage {
                charImage = char
            } else if char.uuid == BleProtocol.charNotifForward {
                charNotif = char
            } else if char.uuid == BleProtocol.charTelemetry {
                charTelemetry = char
            }
        }

        guard charLatest != nil, charWrite != nil else {
            invalidateDeadLink(reason: "required clipboard characteristics missing")
            failAllPendingQueues(with: BleError.characteristicNotFound)
            return
        }

        cancelConnectionTimeouts()
        // Prove possession of the pair token before any GATT reads, subscribes, or writes.
        writePairToken()

        if let char = charLatest, isLiveSyncing || isClipboardNotifySubscribed {
            peripheral.setNotifyValue(true, for: char)
        }
        if let char = charControl {
            peripheral.setNotifyValue(true, for: char)
            peripheral.readValue(for: char)
        }
        if let char = charImage {
            peripheral.setNotifyValue(true, for: char)
        }
        if let char = charNotif {
            peripheral.setNotifyValue(true, for: char)
            peripheral.readValue(for: char)
        }
        if let char = charTelemetry {
            peripheral.setNotifyValue(true, for: char)
            peripheral.readValue(for: char)
        }
        if !didSendMacName, charNotif != nil {
            didSendMacName = true
            // Tell the Android which computer is on the other end so its tile and
            // ongoing card can show the real device name instead of a fallback.
            let macName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
            writeNotifCommand(opcode: BleProtocol.notifOpMacName, body: ["name": macName])
        }
        startKeepalive()
        // Queued after the pair-token write on the same characteristic, so the
        // Android is authorized by the time this lands.
        requestShareManifest()
        PersistentLogStore.shared.log("ble ready · notif=\(charNotif != nil) control=\(charControl != nil)")
        onGattStatusChange?(true)
        let callbacks = connectCompletionQueue
        connectCompletionQueue.removeAll()
        callbacks.forEach { $0(.success(())) }
    }

    func completeLatestClip(_ envelope: ClipTextEnvelope, ops: [PendingOp<ClipTextEnvelope>]) {
        lastKnownClipText = envelope.text
        ops.forEach { $0.completion(.success(envelope)) }
        // Auto-sync dispatch only: an explicit pull still completes above.
        if !isMirrorClipboardPaused {
            onPhoneClipReceived?(envelope)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        switch characteristic.uuid {
        case BleProtocol.charClipLatest: handleLatestClipValue(characteristic, error: error)
        case BleProtocol.charAdbControl: handleControlValue(characteristic, error: error)
        case BleProtocol.charTelemetry: handleTelemetryValue(characteristic, error: error)
        case BleProtocol.charClipImage: handleClipImageValue(characteristic, error: error)
        case BleProtocol.charNotifForward: handleNotifForwardValue(characteristic, error: error)
        default: break
        }
    }

    func handleLatestClipValue(_ characteristic: CBCharacteristic, error: Error?) {
        let ops = pendingReadLatest.takeAll()
        ops.forEach { $0.workItem.cancel() }

        if let error = error {
            ops.forEach { $0.completion(.failure(error)) }
            return
        }

        let data = characteristic.value ?? Data()
        // 1-byte 0x00 is the overflow marker; real envelopes start with an
        // 8-byte seq plus 8-byte timestamp (always >= 16 bytes).
        if data.count == 1, data.first == 0 {
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard let psm = await self.ensureL2capPsm(),
                      let raw = await self.fetchViaL2cap(psm: psm, path: "/clip/latest"),
                      let envelope = ClipTextEnvelope.parse(raw) else {
                    ops.forEach { $0.completion(.failure(BleError.timeout("reading large clipboard"))) }
                    return
                }
                self.completeLatestClip(envelope, ops: ops)
            }
            return
        }

        guard let envelope = ClipTextEnvelope.parse(data) else {
            ops.forEach { $0.completion(.failure(BleError.invalidPayload("CB01"))) }
            return
        }
        completeLatestClip(envelope, ops: ops)
    }

    func handleControlValue(_ characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            pendingAdbPort.failAll(error)
            return
        }

        // Share count reply/push reuses CB04: [0x0A][count].
        if let data = characteristic.value, data.count >= 2, data[0] == BleProtocol.shareOpManifest {
            onShareManifest?(Int(data[1]))
            return
        }

        // Install result reply reuses CB04: [0x0B][0x00] or [0x0B][0x01][error UTF-8].
        if let data = characteristic.value, data.count >= 2, data[0] == BleProtocol.installOpApk {
            let message = data.count > 2 ? String(decoding: data[2...], as: UTF8.self) : ""
            let result: Result<Bool, Error> = data[1] == 0
                ? .success(true)
                : .failure(BleError.adbFailed(message.isEmpty ? "Android install failed" : message))
            if let op = pendingInstall.takeFirst() {
                op.workItem.cancel()
                op.completion(result)
            }
            return
        }

        // Storage endpoint reply reuses CB04: [0x08][port 2B BE][IPv4 4B][token].
        if let data = characteristic.value, data.count >= 7, data[0] == BleProtocol.fsOpStart {
            let port = Int(data[1]) << 8 | Int(data[2])
            let ip = "\(data[3]).\(data[4]).\(data[5]).\(data[6])"
            let token = data.count > 7 ? String(decoding: data[7...], as: UTF8.self) : ""
            pendingFs.succeedAll((ip: ip, port: port, token: token))
            return
        }

        guard let data = characteristic.value,
              let state = AdbState(controlPayload: data)
        else {
            pendingAdbPort.failAll(BleError.adbFailed("Invalid ADB payload from Android"))
            return
        }

        onAdbState?(state, AdbState.wifiIp(controlPayload: data))

        switch state {
        case .active(let ep):
            pendingAdbPort.succeedAll((ip: ep.ip, port: ep.port))
        case .ready:
            // Intermediate capability update while 0x01 activation may still be in flight.
            break
        default:
            pendingAdbPort.failAll(BleError.adbFailed(state.failureMessage))
        }
    }

    func handleTelemetryValue(_ characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let data = characteristic.value, !data.isEmpty else { return }
        let bytes = [UInt8](data)
        // Chunked telemetry envelope: [0x80][seq:1B][idx:1B][total:1B][chunkBytes...]
        if bytes[0] == 0x80, bytes.count >= 4 {
            let seq = bytes[1]
            let idx = Int(bytes[2])
            let total = Int(bytes[3])
            guard total > 0, idx < total else { return }
            let now = Date()
            telemetryChunkBuffers = telemetryChunkBuffers.filter {
                now.timeIntervalSince($0.value.updatedAt) < 5
            }
            var entry = telemetryChunkBuffers[seq] ?? (total: total, chunks: [:], updatedAt: now)
            if entry.total != total {
                // Seq reused for a new payload before the old one finished.
                entry = (total: total, chunks: [:], updatedAt: now)
            }
            entry.updatedAt = now
            entry.chunks[idx] = Data(bytes.dropFirst(4))
            if entry.chunks.count == total {
                telemetryChunkBuffers.removeValue(forKey: seq)
                var reassembled = Data()
                for i in 0..<total {
                    guard let part = entry.chunks[i] else { return }
                    reassembled.append(part)
                }
                if let telemetry = DeviceTelemetry(cborData: reassembled) {
                    onTelemetryReceived?(telemetry)
                }
            } else {
                telemetryChunkBuffers[seq] = entry
            }
            return
        }
        guard let telemetry = DeviceTelemetry(cborData: data) else { return }
        onTelemetryReceived?(telemetry)
    }

    func handleClipImageValue(_ characteristic: CBCharacteristic, error: Error?) {
        guard let data = characteristic.value, !data.isEmpty else { return }
        let bytes = [UInt8](data)
        let action = bytes[0]
        if action == 0x01 && bytes.count >= 57 { // Image Available (57B frame)
            let port = Int(bytes[1]) << 8 | Int(bytes[2])
            let size = Int(bytes[3]) << 24 | Int(bytes[4]) << 16 | Int(bytes[5]) << 8 | Int(bytes[6])
            let shaHex = bytes[7..<39].map { String(format: "%02x", $0) }.joined()
            let psm = Int(bytes[39]) << 8 | Int(bytes[40])
            let seq = bytes[41..<49].reduce(Int64(0)) { ($0 << 8) | Int64($1) }
            let ts = bytes[49..<57].reduce(Int64(0)) { ($0 << 8) | Int64($1) }
            phoneL2capPsm = psm
            onPhoneImageAvailable?(port, size, shaHex, psm, seq, ts)
        } else if action == 0x03 && bytes.count >= 5 + PhoneHttp.tokenLength { // Server Ready
            let port = Int(bytes[1]) << 8 | Int(bytes[2])
            let psm = Int(bytes[3]) << 8 | Int(bytes[4])
            phoneL2capPsm = psm
            if let token = String(bytes: bytes[5..<(5 + PhoneHttp.tokenLength)], encoding: .utf8) {
                PhoneHttp.setToken(token)
            }
            pendingImagePort.succeedAll((port: port, psm: psm))
            onImagePushPortReady?(port, psm)
        }
    }

    func handleNotifForwardValue(_ characteristic: CBCharacteristic, error: Error?) {
        guard let data = characteristic.value, !data.isEmpty else { return }
        handleNotifPacket(data)
    }


    func handleNotifPacket(_ data: Data) {
        let bytes = [UInt8](data)
        // Chunked frame envelope: [0x80][seq:1B][idx:1B][total:1B][chunkBytes...]
        if bytes[0] == 0x80, bytes.count >= 4 {
            let seq = bytes[1]
            let idx = Int(bytes[2])
            let total = Int(bytes[3])
            guard total > 0, idx < total else { return }
            var entry = notifChunkBuffers[seq] ?? (total: total, chunks: [:])
            entry.chunks[idx] = Data(bytes.dropFirst(4))
            if entry.chunks.count == total {
                notifChunkBuffers.removeValue(forKey: seq)
                var reassembled = Data()
                for i in 0..<total {
                    guard let part = entry.chunks[i] else { return }
                    reassembled.append(part)
                }
                decodeAndDispatchNotifFrame(reassembled)
            } else {
                notifChunkBuffers[seq] = entry
            }
            return
        }

        // Direct read of CB06 returns raw CBOR map (top-5 apps + status) without frame header
        // Note: CBOR map major type 5 starts with 0xA0..0xBF. Frame opcodes are 0x01..0x20.
        if bytes[0] >= 0xA0 && bytes[0] <= 0xBF {
            if let dict = (try? CborCodec.decode(data)) as? [String: Any] {
                if let psm = (dict["psm"] as? Int64).map(Int.init) { phoneL2capPsm = psm }
                onNotifConfigReceived?(dict)
            }
            return
        }

        decodeAndDispatchNotifFrame(data)
    }

}
