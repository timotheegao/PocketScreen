import Foundation

/// All samples are monotonic, on the transport actor. Only sustained input
/// with real, promptly presented picture updates earns a faster subscription.
struct StandardCadence {
    private(set) var interval: Int32 = 60
    private var lastInput: UInt64?
    func idle(_ now: UInt64) -> Bool { lastInput.map { now &- $0 > 350_000_000 } ?? true }
    private var since: UInt64?
    private var pictures = 0
    private var bytes = 0
    private var peakAge: UInt64 = 0

    mutating func input(_ now: UInt64) {
        if let lastInput, now &- lastInput > 300_000_000 { reset(now) }
        lastInput = now
        if since == nil { since = now }
    }

    mutating func picture(bytes: Int, age: UInt64) {
        pictures += 1
        self.bytes += bytes
        peakAge = max(peakAge, age)
    }

    private mutating func reset(_ now: UInt64) {
        since = now
        pictures = 0
        bytes = 0
        peakAge = 0
    }

    mutating func evaluate(_ now: UInt64, stalled: Bool) -> Bool {
        let previous = interval
        if stalled || peakAge > 100_000_000 || idle(now) {
            interval = 60
            reset(now)
        } else if let since, now &- since >= 1_200_000_000 {
            if pictures >= 6 && bytes > 0 && peakAge < 65_000_000 {
                interval = previous <= 33 && peakAge < 32_000_000 && pictures >= 16 ? 20 : 33
            } else {
                interval = 60
            }
            reset(now)
        }
        return interval != previous
    }
}
