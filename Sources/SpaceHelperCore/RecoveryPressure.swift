import Foundation

/// Scheduling only. Neither a quiet interval nor the deadline proves that an
/// index is current. Only a fresh scan with an intact replay can do that.
struct RecoveryPressure {
    struct Policy {
        var burst = 1_024
        var quietSeconds: TimeInterval = 8
        var firstRetry: TimeInterval = 1
        var maximumRetry: TimeInterval = 60
        var maximumWait: TimeInterval = 180
    }

    var policy = Policy()
    private var bucketStart: TimeInterval?
    private var count = 0
    private var busyUntil: TimeInterval = 0
    private var lastLoss: TimeInterval = 0
    private var retries = 0
    private var earliest: TimeInterval = 0
    private var lossQuiet: TimeInterval = 0
    private var deadline: TimeInterval?
    private(set) var lossFlags: UInt32 = 0
    private(set) var supersededEvents = 0

    var waiting: Bool { deadline != nil }
    var invalidated: Bool { lossFlags != 0 }

    mutating func receive(_ events: Int, now: TimeInterval) {
        if bucketStart == nil || now - (bucketStart ?? now) >= 1 {
            bucketStart = now
            count = 0
        }
        count += events
        if count >= policy.burst { busyUntil = now + policy.quietSeconds }
    }

    func busy(at now: TimeInterval) -> Bool { now < busyUntil }

    mutating func invalidate(flags: UInt32, count: Int, now: TimeInterval) {
        if flags != 0 {
            lastLoss = now
            lossFlags |= flags
        }
        supersededEvents += count
    }

    mutating func deferScan(now: TimeInterval) {
        let delay = min(policy.maximumRetry, policy.firstRetry * Double(1 << min(retries, 16)))
        retries += 1
        earliest = now + delay
        lossQuiet = min(policy.quietSeconds, delay)
        deadline = now + policy.maximumWait
    }

    func remaining(at now: TimeInterval) -> TimeInterval {
        guard let deadline else { return 0 }
        let quiet = lastLoss + lossQuiet
        return max(0, min(deadline, max(earliest, quiet, busyUntil)) - now)
    }

    mutating func beginScan() {
        earliest = 0
        deadline = nil
        lossFlags = 0
        supersededEvents = 0
    }

    mutating func completed() {
        beginScan()
        retries = 0
    }
}
