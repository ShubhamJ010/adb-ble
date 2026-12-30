import AVFoundation
import Carbon.HIToolbox
import XCTest
@testable import AdbBle

/// Gates added after review: unsupported scrcpy versions fail loudly
/// instead of guessing server arguments, and a dropped ADB transport
/// tears a live session down instead of freezing the last frame.
final class MirrorGateTests: XCTestCase {
}
