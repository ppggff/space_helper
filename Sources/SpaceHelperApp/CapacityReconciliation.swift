import Foundation
import SpaceHelperCore

/// Physical usage and per-path allocated bytes are different measurements.
/// Keep the residual explicit. In particular, never charge VM to a folder.
struct CapacityMinute: Sendable {
    let key: Int
    let before: VolumeCapacitySample
    let after: VolumeCapacitySample
    let largestJump: Int64
    let continuous: Bool

    func event(activity: SpaceActivity, caughtUp: Bool?) -> DiagnosticsEvent {
        var event = DiagnosticsEvent(category: "capacity_reconciliation")
        event.date = Date(timeIntervalSince1970: TimeInterval((key + 1) * 60))
        event.details["largestStepBytes"] = String(largestJump)
        event.details["fromSample"] = String(before.date.timeIntervalSince1970)
        event.details["throughSample"] = String(after.date.timeIntervalSince1970)
        event.details["caughtUp"] = caughtUp.map { String($0) } ?? "unknown"
        guard continuous, let c0 = before.capacity, let c1 = after.capacity,
              let d0 = before.used[VolumeCapacitySample.dataMount],
              let d1 = after.used[VolumeCapacitySample.dataMount] else {
            event.details["status"] = "missingCapacity"
            return event
        }
        let used = (c1 - after.available) - (c0 - before.available)
        let data = d1 - d0
        event.details["diskDeltaBytes"] = String(used)
        event.details["dataDeltaBytes"] = String(data)
        event.details["outsideDataBytes"] = String(used - data)
        let vm = "/System/Volumes/VM"
        if let old = before.used[vm], let new = after.used[vm] {
            event.details["vmDeltaBytes"] = String(new - old)
        }
        guard let minute = activity.rootMinute(key) else {
            event.details["status"] = "missingActivity"
            return event
        }
        let residual = data - minute.net
        event.details["directoryDeltaBytes"] = String(minute.net)
        if minute.possiblySharedAllocationDelta != 0 {
            event.details["possiblySharedPathDeltaBytes"] = String(minute.possiblySharedAllocationDelta)
        }
        event.details["unexplainedBytes"] = String(residual)
        event.details["largeResidual"] = String(residual.magnitude >= 500_000_000)
        event.details["limited"] = String(minute.limited)
        event.details["incompleteCoverage"] = String(minute.incompleteCoverage)
        event.details["status"] = caughtUp == true ? "sampled" : "unverified"
        for (source, bytes) in minute.sources where source != ActivityReport.sharedAllocationKey {
            event.details["source." + source] = String(bytes)
        }
        return event
    }
}

/// Uses the existing capacity samples, including the last sample *before* each
/// minute boundary. A missing boundary is a gap, never a zero-byte observation.
struct CapacityReconciliation {
    private var baseline: VolumeCapacitySample?
    private var previous: VolumeCapacitySample?
    private var continuous = true
    private var largestJump: Int64 = 0

    mutating func observe(_ sample: VolumeCapacitySample) -> CapacityMinute? {
        defer { previous = sample }
        guard let last = previous else { return nil }
        let interval = sample.date.timeIntervalSince(last.date)
        guard interval >= 0 else {
            self = Self()
            return nil
        }
        let key = Int(last.date.timeIntervalSince1970) / 60
        let next = Int(sample.date.timeIntervalSince1970) / 60
        var result: CapacityMinute?
        if key != next {
            if let baseline {
                result = CapacityMinute(key: key, before: baseline, after: last, largestJump: largestJump,
                                        continuous: continuous && interval <= 10 && next == key + 1)
            }
            baseline = interval <= 10 && next == key + 1 ? last : nil
            largestJump = 0
            continuous = true
        }
        continuous = continuous && interval <= 10
        let jump = last.available - sample.available
        if jump.magnitude > largestJump.magnitude { largestJump = jump }
        return result
    }
}

extension CapacityReconciliation {
    static func verify() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let activity = SpaceActivity(root: "/", now: start - 30)
        let path = "/restricted"
        activity.observeRestricted(path: path, measured: 10, indexed: 0, now: start + 2)
        activity.observeRestricted(path: path, measured: 110, indexed: 0, now: start + 4)
        var ledger = Self()
        var closed: CapacityMinute?
        func sample(_ time: Int) -> VolumeCapacitySample {
            let step: Int64 = time < 0 ? 0 : 1
            return VolumeCapacitySample(date: start + Double(time),
                                        available: 3_000_000_000 - step * 400_000_100,
                                        used: [VolumeCapacitySample.dataMount: 1_000_000_000 + step * 500_000_100,
                                               "/System/Volumes/VM": 200_000_000 - step * 100_000_000],
                                        capacity: 5_000_000_000)
        }
        for time in stride(from: -2, through: 60, by: 2) {
            if let minute = ledger.observe(sample(time)) { closed = minute }
        }
        guard let closed else { throw SelfTest.Failure("Missing capacity reconciliation") }
        let details = closed.event(activity: activity, caughtUp: true).details
        guard details["status"] == "sampled", details["unexplainedBytes"] == "500000000",
              details["largeResidual"] == "true", details["source.restricted"] == "100",
              details["vmDeltaBytes"] == "-100000000", details["outsideDataBytes"] == "-100000000",
              details["largestStepBytes"] == "400000100",
              closed.event(activity: activity, caughtUp: false).details["status"] == "unverified",
              ledger.observe(sample(180))?.event(activity: activity, caughtUp: true).details["status"] == "missingCapacity"
        else { throw SelfTest.Failure("Capacity sample gap, volume split or threshold mismatch") }
        print("CAPACITY_RECONCILIATION PASS (minute boundary, VM, sources, threshold and interruption)")
    }
}

extension CapacityMinute {
    func event(activity: SpaceActivity, progress: [String: String]) -> DiagnosticsEvent {
        var event = self.event(activity: activity, caughtUp: progress["boundaryStatus"] == "complete")
        if let count = Int(progress["coverageDenials"] ?? ""), count > 0, event.details["incompleteCoverage"] != nil {
            event.details["incompleteCoverage"] = "true"
        }
        event.details.merge(progress) { _, new in new }
        return event
    }
}
