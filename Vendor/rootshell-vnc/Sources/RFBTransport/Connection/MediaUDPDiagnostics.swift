import Foundation
import Synchronization

/// Only the value types below this boundary enter the cache. In particular
/// no socket address, user-provided string or packet is Encodable.
struct MediaUDPSlot: Encodable, Sendable {
    struct Counts: Encodable, Sendable {
        var raw = 0, filtered = 0, rejected = 0, replay = 0, valid = 0
    }

    var streamIndex: Int?
    var family = 0, companionFamily = 0
    var bound = false, companionBound = false
    var firstSendErrno: Int32?
    var sendErrors = 0
    var sources = ["direct": Counts(), "v4-loop": Counts(), "v6-loop": Counts()]
    var firstValidMs: UInt64?
    var firstProtectedFeedbackMs: UInt64?

    var cleanProbe: Bool {
        bound && (companionFamily == 0 || companionBound)
            && firstSendErrno == 0 && sendErrors == 0
            && sources.values.allSatisfy { $0.raw == $0.filtered }
    }
}

public enum MediaUDPEnd: String, Encodable, Sendable {
    case ended, locked, silent, mediaFailure, pictureTimeout, socketFailure
}

struct MediaUDPRecord: Encodable, Sendable {
    let generation: UInt64
    enum Path: String, Encodable { case tailscale, direct }
    let path: Path
    let elapsedMs: UInt64
    let negotiatedPixels: [Int]
    let receivedPixels: [Int]
    let firstPictureMs: UInt64?
    let slots: [MediaUDPSlot]
    let reason: MediaUDPEnd
}

/// The serial writer holds the high-water mark through the atomic rename.
/// Older transports may retire after a replacement has already disconnected.
final class MediaUDPArchive: Sendable {
    @TaskLocal static var shared = MediaUDPArchive()
    private let sequence = Mutex<UInt64>(0)
    private let queue = DispatchQueue(label: "PocketScreen.media.snapshot", qos: .utility)
    private let latest = Mutex<UInt64>(0)
    let url: URL

    init(directory: URL = URL.cachesDirectory) {
        url = directory.appending(path: "last-media-udp.json")
    }

    func next() -> UInt64 { sequence.withLock { $0 += 1; return $0 } }

    func write(_ record: MediaUDPRecord) {
        queue.async { [self] in
            latest.withLock { last in
                guard last < record.generation else { return }
                last = record.generation
                try? JSONEncoder().encode(record).write(to: url, options: .atomic)
            }
        }
    }

    #if DEBUG
    func flush() { queue.sync {} }
    #endif
}

/// Separate windows for each authenticated SSRC and protocol. Accept late
/// packets once for the jitter buffer, never for moving the feedback route.
struct MediaReplayWindow {
    enum Result { case advance, late, replay }
    private var highest: UInt32?
    private var bits: UInt128 = 0

    mutating func check(_ index: UInt32, rtp: Bool) -> Result {
        guard let highest else {
            self.highest = index
            bits = 1
            return .advance
        }
        let delta = rtp ? Int(Int16(truncatingIfNeeded: index &- highest)) : Int(index) - Int(highest)
        if delta > 0 {
            bits = (bits << delta) | 1
            self.highest = index
            return .advance
        }
        guard delta > -128 else { return .replay }
        let mask = UInt128(1) << -delta
        guard bits & mask == 0 else { return .replay }
        bits |= mask
        return .late
    }

}
