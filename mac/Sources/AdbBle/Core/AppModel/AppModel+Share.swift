import AppKit
import CryptoKit
import UniformTypeIdentifiers

extension AppModel {
    // MARK: - Android -> Mac

    /// CB04 `0x0A` landed: the Android's single slot has this many files.
    static let batchAdjectives = [
        "amber", "brisk", "calm", "clever", "coral", "crisp", "dusky", "eager",
        "fleet", "gentle", "golden", "hazel", "ivory", "jolly", "lunar", "mellow",
        "misty", "nimble", "opal", "placid", "quick", "quiet", "rapid", "rosy",
        "sable", "silent", "silver", "sunny", "swift", "tidy", "velvet", "witty"
    ]

    static let batchNouns = [
        "atlas", "beacon", "cedar", "comet", "cove", "delta", "ember", "falcon",
        "fern", "glade", "harbor", "heron", "island", "juniper", "kite", "lagoon",
        "lantern", "maple", "marble", "meadow", "nebula", "otter", "pebble", "pine",
        "quartz", "raven", "river", "sparrow", "summit", "thunder", "willow", "zephyr"
    ]

    /// The pill's one-line name for a send with no batch folder yet: the item's
    /// own name, or two fresh batch words when several items share at once.
}
