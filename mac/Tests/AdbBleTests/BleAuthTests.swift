@testable import AdbBle
import CoreBluetooth
import Foundation
import XCTest

final class BleAuthTests: XCTestCase {
    /// The repair loop for a rejected subscribe/write keys off ATT
    /// insufficient-authentication. Detection must match the NSError
    /// CoreBluetooth actually delivers (domain + code), not rely on
    /// Swift error-enum bridging alone.
    func testInsufficientAuthErrorDetection() {
        let auth = NSError(
            domain: CBATTErrorDomain,
            code: CBATTError.insufficientAuthentication.rawValue
        )
        XCTAssertTrue(BleHandshake.isInsufficientAuthError(auth))

        let otherAtt = NSError(domain: CBATTErrorDomain, code: CBATTError.invalidHandle.rawValue)
        XCTAssertFalse(BleHandshake.isInsufficientAuthError(otherAtt))

        let otherDomain = NSError(
            domain: CBErrorDomain,
            code: CBATTError.insufficientAuthentication.rawValue
        )
        XCTAssertFalse(BleHandshake.isInsufficientAuthError(otherDomain))
    }
}
