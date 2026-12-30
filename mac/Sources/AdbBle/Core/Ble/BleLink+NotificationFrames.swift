import CoreBluetooth
import Foundation

extension BleLink {
    func decodeAndDispatchNotifFrame(_ frame: Data) {
        guard let (msgType, decoded) = try? CborCodec.decodeFrame(frame) else { return }
        switch msgType {
        case 0x01:
            if let dict = decoded as? [String: Any] { onPhoneNotifReceived?(dict) }
        case 0x06:
            if let arr = decoded as? [[String: Any]] { onPhoneNotifBatchReceived?(arr) }
        case 0x07:
            if let dict = decoded as? [String: Any] { onPhoneNotifDelta?(dict) }
        case 0x08:
            if let dict = decoded as? [String: Any], let nk = dict["nk"] as? String {
                onPhoneNotifRemoved?(nk)
            }
        case 0x09:
            if let dict = decoded as? [String: Any] { onPhoneCallState?(dict) }
        case 0x0A:
            if let dict = decoded as? [String: Any] { onPhoneMediaState?(dict) }
        case BleProtocol.macMediaCmdFrame:
            if let dict = decoded as? [String: Any], let cmd = dict["cmd"] as? String {
                onMacMediaCommand?(cmd)
            }
        case BleProtocol.streamOpenedFrame:
            let dismissed = (decoded as? [String: Any])?["dismissed"] as? Bool ?? false
            onStreamOpened?(dismissed)
        case BleProtocol.eventFrame:
            if let dict = decoded as? [String: Any], let topic = dict["t"] as? String {
                onEventReceived?(topic, dict["d"] as? String)
            }
        case 0x0B:
            if let dict = decoded as? [String: Any], let on = dict["on"] as? Bool {
                onPhoneScreenState?(on)
            }
        case 0x0C:
            if let dict = decoded as? [String: Any] {
                let pct = (dict["pct"] as? Int64).map(Int.init) ?? 0
                let charging = (dict["charging"] as? Bool) ?? false
                onPhoneBatteryNotification?(pct, charging)
            }
        case 0x20:
            if let dict = decoded as? [String: Any] {
                if let psm = (dict["psm"] as? Int64).map(Int.init) { phoneL2capPsm = psm }
                onNotifConfigReceived?(dict)
            }
        default:
            break
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didOpen channel: CBL2CAPChannel?, error: Error?) {
        let requested = channel.map { $0.psm }
        let index = pendingL2capOpens.firstIndex { open in
            requested.map { $0 == open.psm } ?? false
        } ?? pendingL2capOpens.indices.first
        guard let index else {
            // No waiter (cancelled open): close the late channel instead of leaking it.
            if let channel { Self.closeL2capChannel(channel) }
            return
        }
        let open = pendingL2capOpens.remove(at: index)
        open.continuation.resume(returning: error == nil ? channel : nil)
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        // Any successful GATT write proves the link is alive.
        if error == nil {
            noteKeepaliveSuccess()
        }
        if characteristic.uuid == BleProtocol.charAdbControl {
            if let error {
                pairWriteInFlight = false
                PersistentLogStore.shared.log("control write error: \(error.localizedDescription)")
                noteKeepaliveFailure()
                if Self.isInsufficientAuthError(error) {
                    retryPairToken()
                }
                pendingFs.failAll(error)
                pendingInstall.failAll(error)
                pendingAdbPort.failAll(error)
            } else if pairWriteInFlight {
                pairWriteInFlight = false
                reassertSubscriptionsAfterPair(peripheral)
            }
            return
        }
        guard characteristic.uuid == BleProtocol.charClipWrite else {
            if let error = error {
                PersistentLogStore.shared.log("write error (\(characteristic.uuid.uuidString)): \(error.localizedDescription)")
            }
            return
        }
        let ops = pendingWrite.takeAll()
        ops.forEach { $0.workItem.cancel() }

        if let error = error {
            invalidateDeadLink(reason: "write error: \(error.localizedDescription)")
            ops.forEach { $0.completion(.failure(BleError.writeFailed(error.localizedDescription))) }
        } else {
            ops.forEach { $0.completion(.success(())) }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            // A subscribe that lands before the pair proof is rejected
            // phone-side and the device never joins the notify set, so
            // replies on this characteristic vanish silently. Re-prove
            // the token, then re-subscribe: the pair write queues ahead
            // of the CCCD write on the ATT bearer.
            if Self.isInsufficientAuthError(error) {
                PersistentLogStore.shared.log("subscribe auth rejected (\(characteristic.uuid.uuidString)) · re-pairing")
                retryPairToken()
                peripheral.setNotifyValue(true, for: characteristic)
            } else {
                PersistentLogStore.shared.log("subscribe error (\(characteristic.uuid.uuidString)): \(error.localizedDescription)")
            }
            return
        }
        guard characteristic.uuid == BleProtocol.charNotifForward,
              characteristic.isNotifying
        else { return }
        writeNotifCommand(opcode: 0x16)
    }
}
