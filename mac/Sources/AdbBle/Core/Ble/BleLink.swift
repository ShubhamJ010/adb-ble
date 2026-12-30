import AppKit
import CoreBluetooth
import Foundation

/// BLE central link: handshake, GATT transport, and clipboard/notification streams.
final class BleLink: NSObject, CBPeripheralDelegate {
    // MARK: - Callbacks (always dispatched on main queue)

    var onEndpoint: ((Endpoint, Int, String?) -> Void)?
    var onTimeout: (() -> Void)?
    var onStateChange: ((CBManagerState) -> Void)?
    var onPhoneClipReceived: ((ClipTextEnvelope) -> Void)?
    var onPhoneImageAvailable: ((_ port: Int, _ size: Int, _ sha256: String, _ psm: Int, _ seq: Int64, _ lastCopiedAtMs: Int64) -> Void)?
    var onImagePushPortReady: ((_ port: Int, _ psm: Int) -> Void)?
    var onMacImageDetected: ((_ data: Data, _ mimeType: String) -> Void)?
    var onMacClipCopied: ((String) -> Void)?
    var onClipPushed: ((String) -> Void)?
    /// True while the owner wants Mac→Android clips held locally instead of sent.
    var shouldHoldClipForPhone: (() -> Bool)?
    /// Hands a detected clip back to the owner so it can be held.
    var onClipHeld: ((String) -> Void)?
    var onAutoWriteFailed: ((String, Error) -> Void)?
    /// Optional transform for outgoing Mac -> phone clips (e.g. stamping copied browser video URLs).
    var prepareOutgoingClip: ((String, @escaping (String) -> Void) -> Void)?
    var onGattStatusChange: ((Bool) -> Void)?
    /// Fired when the GATT link drops while live sync is active. The owner decides
    /// whether to retry now, back off, or sleep.
    var onLinkLost: (() -> Void)?

    // CB06 Notification Forwarding callbacks (always on main queue)
    var onNotifConfigReceived: (([String: Any]) -> Void)?
    var onPhoneNotifReceived: (([String: Any]) -> Void)?
    var onPhoneNotifBatchReceived: (([[String: Any]]) -> Void)?
    var onPhoneNotifDelta: (([String: Any]) -> Void)?
    var onPhoneNotifRemoved: ((String) -> Void)?
    var onPhoneCallState: (([String: Any]) -> Void)?
    var onPhoneMediaState: (([String: Any]) -> Void)?
    /// Phone transport command for the Mac media mirror (frame 0x0E).
    var onMacMediaCommand: ((String) -> Void)?
    /// Phone ack: stream offer opened (false) or dismissed via Copy (true).
    var onStreamOpened: ((Bool) -> Void)?
    var onPhoneScreenState: ((Bool) -> Void)?
    var onPhoneBatteryNotification: ((Int, Bool) -> Void)?
    var onTelemetryReceived: ((DeviceTelemetry) -> Void)?
    var onAdbState: ((AdbState, String?) -> Void)?
    /// Phone -> Mac generic event bridge frame (0x10): (topic, optional payload).
    var onEventReceived: ((String, String?) -> Void)?

    // MARK: - CoreBluetooth Objects

    var central: CBCentralManager?
    var activePeripheral: CBPeripheral?
    /// Bluetooth peripheral name as reported by CoreBluetooth (e.g. "SJ's OnePlus 8T").
    var charLatest: CBCharacteristic?
    var charWrite: CBCharacteristic?
    var charControl: CBCharacteristic?
    var charImage: CBCharacteristic?
    var charNotif: CBCharacteristic?
    var charTelemetry: CBCharacteristic?

    // MARK: - State

    var isProbing = false
    /// Advertising/scanning actually started for the current probe.
    var probeStarted = false
    var probeTimeoutWork: DispatchWorkItem?
    var pendingTimeout: TimeInterval = BleProtocol.defaultTimeout

    /// A quiet probe: failures are reported only through the completion handler,
    /// never as a user-facing timeout.
    var isLinkProbe = false

    var isLiveSyncing = false
    var isPasteboardNotificationEnabled = false
    /// Mirror live: native scrcpy clipboard owns sync (ADR-0014). The
    /// pasteboard watcher keeps running but routes Mac copies to the
    /// mirror instead of BLE; CB01-notify phone clips are not dispatched.
    var isMirrorClipboardPaused = false
    var onMacClipWhileMirrorLive: ((String) -> Void)?

    var syncClipboardImagesEnabled = true
    /// `CB01` is watched for notifications even when the two-way bridge is off.
    var isClipboardNotifySubscribed = false
    /// Android's pending Share Sheet count, pushed on `CB04` 0x0A (ADR-008).
    var onShareManifest: ((Int) -> Void)?
    /// Lazy subscription to `CB06` notification forwarding.
    var isNotifForwardSubscribed = false
    /// Chunk reassembly buffer for CB06 frames larger than ATT MTU.
    var notifChunkBuffers: [UInt8: (total: Int, chunks: [Int: Data])] = [:]
    /// Chunk reassembly buffer for CB07 telemetry larger than ATT MTU.
    var telemetryChunkBuffers: [UInt8: (total: Int, chunks: [Int: Data], updatedAt: Date)] = [:]
    /// Name handshake is per connection, not per characteristic discovery.
    var didSendMacName = false
    /// Last time a stale system pairing was removed, to avoid thrashing.
    var stalePairingResetAt: Date?
    /// Pending L2CAP CoC opens, keyed by PSM so a late reply resumes its own request.
    var pendingL2capOpens: [PendingL2capOpen] = []
    /// Android's active L2CAP PSM for the current GATT connection (0 when unavailable).
    var phoneL2capPsm: Int = 0
    /// Automatically connects to Android GATT server when discovered
    var autoGattConnect = false
    /// Optional phone filter while switching paired devices. Nil accepts any
    /// advertising phone (normal reconnect).
    var advertisementFilter: ((Endpoint, String?) -> Bool)?
    /// Pair token written over ADB at setup. Sent on CB04 before any control
    /// write so a Android set up by this Mac ignores other machines.
    var pairToken: Data?
    var lastPairRetryAt: Date?
    /// True between issuing a pair-token write and its ATT callback. On
    /// success, subscriptions are re-asserted (see reassertSubscriptionsAfterPair).
    var pairWriteInFlight = false
    var liveSyncTimer: Timer?
    var lastMacChangeCount = NSPasteboard.general.changeCount
    var lastKnownClipText: String = ""

    var connectCompletionQueue: [(Result<Void, Error>) -> Void] = []
    var pendingReadLatest = PendingQueue<ClipTextEnvelope>()
    var pendingWrite = PendingQueue<Void>()
    var pendingAdbPort = PendingQueue<(ip: String?, port: Int)>()
    var pendingImagePort = PendingQueue<(port: Int, psm: Int)>()
    var pendingFs = PendingQueue<(ip: String, port: Int, token: String)>()
    var pendingInstall = PendingQueue<Bool>()

    /// Deadline for the GATT connect phase (beacon seen → `didConnect`).
    var connectTimeoutWork: DispatchWorkItem?
    /// Deadline for service/characteristic discovery (`didConnect` → characteristics).
    var discoveryTimeoutWork: DispatchWorkItem?

    /// Liveness probe: a CB04 write is the only reliable way to learn that a
    /// half-open link is dead, because CoreBluetooth keeps reporting the
    /// peripheral as connected until the next write fails.
    var keepaliveTimer: Timer?
    var keepaliveTimeoutWork: DispatchWorkItem?
    var keepaliveInFlight = false
    var keepaliveMisses = 0
    static let keepaliveInterval: TimeInterval = 12
    // Screen-off Android can take >4s to service a GATT write; 10s x 3
    // misses still bounds dead-link detection to ~35s.
    static let keepaliveTimeout: TimeInterval = 10
    static let keepaliveOpcode: UInt8 = 0x06
    static let keepaliveMaxMisses = 3

}
