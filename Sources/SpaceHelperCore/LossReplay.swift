import CoreServices
import Foundation

/// Reads back the part of the device journal that the live stream dropped.
///
/// `UserDropped` means the service discarded queued notifications for this
/// client. The journal still has them, so the live stream can stay open while a
/// second, bounded stream reads `(from, fence]`. The second stream can lose
/// notifications as well; each retry continues from what it already delivered.
struct LossReplay {
    static let repairable = UInt32(kFSEventStreamEventFlagUserDropped)

    struct Policy {
        // Event IDs are not delivered in order. Without a stall the live
        // stream ran up to 59,094 behind its highest ID, and history 32,662.
        var liveMargin: UInt64 = 131_072
        var historyMargin: UInt64 = 65_536
        /// Queued events can still arrive between a stall and the loss notice,
        /// so the range starts from what was delivered this long before it.
        var lookback: TimeInterval = 10
        /// Older points serve a loss that only the delivery check noticed.
        var retention: TimeInterval = 3_600
        var settle: TimeInterval = 2
        var firstPoll: TimeInterval = 0.5
        var maximumPoll: TimeInterval = 3
        /// Consecutive attempts that may end without advancing the cursor.
        var maximumStalls = 8
        /// Even successful readers cannot catch up with unlimited live losses.
        var maximumLiveLosses = 8
        /// Limit for the journal to reach the fence, and for one read.
        var maximumWait: TimeInterval = 600
    }

    /// A fast path for live losses. Progress here means movement of the
    /// device archive, never elapsed time or activity on another stream.
    struct ArchiveWait {
        let started: TimeInterval
        private(set) var checks = 0
        private(set) var last: UInt64?
        private(set) var regressed = false
        private var advancedAt: TimeInterval?
        private var unchanged = 0

        mutating func next(now: TimeInterval, archived: UInt64?, policy: Policy, limit: TimeInterval,
                           canDefer: Bool) -> TimeInterval? {
            checks += 1
            if let archived, let last {
                if archived < last { regressed = true }
                if archived > last {
                    advancedAt = now
                    unchanged = 0
                }
            }
            if let archived { last = archived }
            var remaining = limit - (now - started)
            if canDefer && !regressed {
                // Keep the original deadline for other volumes, startup,
                // missing journals, repeated losses and in-flight readers.
                remaining = min(remaining, 120 - (now - started), 30 - (now - (advancedAt ?? started)))
            }
            guard remaining > 0 else { return nil }
            if canDefer && now - started >= 30 { return min(10, remaining) }
            let delay = min(policy.maximumPoll, policy.firstPoll * Double(1 << min(unchanged, 20)))
            unchanged += 1
            return min(remaining, delay)
        }
    }

    enum RetryTrigger { case maintenance, activity }

    /// Only the startup disk uses time alone. External intervals are a
    /// minimum spacing between genuine changes, never wake-up timers.
    struct RetrySchedule {
        static let lifetime: TimeInterval = 86_400
        private(set) var last: UInt64
        private(set) var due: Date
        private var delay: TimeInterval = 60
        private var checkedAt: TimeInterval?
        private(set) var attempts = 0
        // In-memory only. One blocked restart callback may be completed
        // while this exact activity is still fresh in the same session.
        var pendingActivity: TimeInterval?
        var waitReason: String?

        init(observed: UInt64, saved: Date, uptime: TimeInterval? = nil) {
            last = observed
            due = saved + delay
            checkedAt = uptime
        }

        func isDue(_ trigger: RetryTrigger, at now: Date, uptime: TimeInterval,
                   activityIntervals: [TimeInterval]) -> Bool {
            switch trigger {
            case .maintenance:
                return now >= due
            case .activity:
                guard attempts < activityIntervals.count else { return false }
                return checkedAt.map { uptime - $0 >= activityIntervals[attempts] } ?? true
            }
        }

        mutating func postpone(at now: Date, archived: UInt64?, uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
            pendingActivity = nil
            waitReason = nil
            attempts += 1
            checkedAt = uptime
            if let archived, archived > last {
                last = archived
                delay = 60
            } else {
                delay = min(3_600, delay * 2)
            }
            due = now + delay
        }
    }

    var archiveWait: ArchiveWait?
    let deferred: Bool
    private var lastReadProgress: TimeInterval?

    /// Repeated notifications at an old ID cannot renew a stalled reader.
    /// All attempts of the delayed task share the same absolute budget.
    func remainingReadTime(at now: TimeInterval) -> TimeInterval {
        min(policy.maximumWait - (now - openedAt), 120 - (now - (lastReadProgress ?? openedAt)))
    }

    enum Outcome: Equatable {
        case reading, complete, retry, unusable
    }

    let policy: Policy
    let journal: String
    let openedAt: TimeInterval
    private(set) var from: UInt64
    private(set) var fence: UInt64?
    private(set) var fenceDate = Date()
    private(set) var lostAgain = false
    private(set) var attempt = 0
    private(set) var stalls = 0
    private(set) var replayed = 0
    private(set) var losses = 1
    private var highest: UInt64 = 0

    init(from: UInt64, journal: String, policy: Policy, now: TimeInterval, deferred: Bool = false) {
        self.deferred = deferred
        self.from = from
        self.journal = journal
        self.policy = policy
        openedAt = now
    }

    /// Highest IDs delivered by a stream, sampled about once a second.
    struct Trail {
        /// `date` is when the stream delivered `cursor`, or when it opened there.
        struct Point: Equatable {
            var cursor: UInt64
            var date: Date
        }

        let start: Point
        // The uptime orders samples. It stops during sleep, so keep the date too.
        private var samples: [(at: TimeInterval, point: Point)] = []

        init(start: UInt64, date: Date = Date()) { self.start = Point(cursor: start, date: date) }

        mutating func record(_ cursor: UInt64, now: TimeInterval, date: Date = Date(), policy: Policy) {
            guard now - (samples.last?.at ?? -.infinity) >= min(1, policy.lookback) else { return }
            samples.append((now, Point(cursor: cursor, date: date)))
            let kept = now - max(policy.lookback, policy.retention)
            while samples.count > 1, samples[1].at <= kept { samples.removeFirst() }
        }

        /// Latest point that still precedes a loss noticed at `now`. With
        /// `confirmed`, delivery is only certain up to that cursor.
        func point(beforeLossAt now: TimeInterval, confirmed: UInt64? = nil, policy: Policy) -> Point {
            guard var old = samples.last(where: {
                $0.at <= now - policy.lookback && $0.point.cursor <= confirmed ?? .max
            })?.point else { return start }
            old.cursor = max(start.cursor, old.cursor > policy.liveMargin ? old.cursor - policy.liveMargin : 0)
            return old
        }
    }

    /// The live stream lost more events. The current read still ends at its
    /// own fence; the next one continues there, so no ID falls in between.
    mutating func lose() {
        losses += 1
        lostAgain = true
    }

    /// Everything after `fence` reached the live stream once it recovered.
    mutating func settle(at fence: UInt64) {
        self.fence = max(fence, from)
        fenceDate = Date()
    }

    mutating func beginAttempt() {
        attempt += 1
        highest = 0
    }

    mutating func stall() -> Outcome {
        stalls += 1
        return stalls >= policy.maximumStalls ? .unusable : .retry
    }

    /// Returns the events this range has to deliver and how to proceed.
    mutating func receive(_ events: [FileSystemEvent], now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> (events: [FileSystemEvent], outcome: Outcome) {
        guard let fence else { return ([], .unusable) }
        // A margin beyond the ID space cannot be reached by an event.
        // Only HistoryDone can finish that range without a wrapped stream.
        let (upper, overflow) = fence.addingReportingOverflow(policy.historyMargin)
        var accepted = [FileSystemEvent]()
        accepted.reserveCapacity(events.count)
        var lost = false, finished = false
        for event in events {
            if event.uncertaintyFlags != 0 {
                guard event.uncertaintyFlags == Self.repairable else { return ([], .unusable) }
                lost = true
                break
            }
            // A completion flag on an unusable record cannot prove coverage.
            if deferred && event.flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0 {
                return ([], .unusable)
            }
            if event.flags & UInt32(kFSEventStreamEventFlagHistoryDone) != 0 {
                finished = true
                break
            }
            if event.eventID > highest {
                highest = event.eventID
                if deferred && highest > from { lastReadProgress = now }
            }
            if overflow || event.eventID <= upper { accepted.append(event) }
        }
        replayed += accepted.count
        if finished || (!overflow && highest >= upper) { return (accepted, .complete) }
        guard lost else { return (accepted, .reading) }
        let reached = highest > policy.historyMargin ? highest - policy.historyMargin : 0
        let progress = reached > from ? reached - from : 0
        from += progress
        guard progress > 0, progress >= policy.historyMargin / 4 else { return (accepted, stall()) }
        stalls = 0
        return (accepted, .retry)
    }

    /// Starts the range left by a loss during this read, if there was one.
    mutating func advance() -> Bool {
        guard lostAgain, let fence else { return false }
        from = fence
        lostAgain = false
        self.fence = nil
        stalls = 0
        return true
    }
}

/// A pending check may outlive the history checkpoint. Keep disjoint gaps
/// separate across a crash. Older versions read the latest start/end pair.
struct PendingVerification: Codable {
    /// Only a delayed archive may wait for the normal calibration date.
    /// A missing field (including every older marker) means possible loss.
    struct ArchiveBoundary: Codable {
        let journal: String
        let since: UInt64
        let through: UInt64
        /// Evidence from a dropped live stream. A missing field identifies
        /// a startup tail, which can bridge a gap only in its own session.
        var liveObserved: UInt64?

        var observed: UInt64 { liveObserved ?? since }
        var valid: Bool { since > 0 && since <= observed && observed < through }
    }
    private(set) var archive: ArchiveBoundary?
    mutating func requireCalibration() { archive = nil }

    // The new session also needs coverage up to its first post-registration
    // event. Expanding the range must not renew the age of the old task.
    mutating func includeStartup(since: UInt64, through: UInt64, archived: UInt64, journal: String) -> Bool {
        guard let old = archive, let previous = old.liveObserved, old.journal == journal,
              old.since > 0, old.since <= previous, previous < old.through, archived >= previous,
              through > since, through > archived else { return false }
        archive = ArchiveBoundary(journal: journal, since: min(since, old.since),
                                  through: max(through, old.through), liveObserved: archived)
        return true
    }

    let start: Date
    let end: Date
    private let earlier: [MonitoringGap]?
    var gaps: [MonitoringGap] { (earlier ?? []) + [MonitoringGap(start: start, end: end)] }

    init(previous: Self?, since: Date, until: Date, archive: ArchiveBoundary? = nil) {
        self.archive = archive
        var ranges = previous?.gaps ?? []
        // Wall time may move backwards across or within a loss. Insert
        // in time order without truncating or joining unrelated intervals.
        var gap = MonitoringGap(start: min(since, until), end: max(since, until))
        let position = ranges.firstIndex { $0.end >= gap.start } ?? ranges.endIndex
        var limit = position
        while limit < ranges.count, ranges[limit].start <= gap.end {
            gap.start = min(gap.start, ranges[limit].start)
            gap.end = max(gap.end, ranges[limit].end)
            limit += 1
        }
        ranges.replaceSubrange(position..<limit, with: [gap])
        // Conservatively combine the oldest gaps instead of losing evidence.
        if ranges.count > 32 {
            ranges[1].start = ranges[0].start
            ranges.removeFirst()
        }
        let latest = ranges.removeLast()
        start = latest.start
        end = latest.end
        earlier = ranges.isEmpty ? nil : ranges
    }
}

/// Dropped events invalidate the whole stream. A reported subtree is only
/// a priority hint, never evidence that other subtrees stayed unchanged.
package struct LocalRepairHints {
    package static let lifetime: TimeInterval = 60
    package static let minimumInterval: TimeInterval = 10
    private var paths: [String] = []
    private var lastHint: TimeInterval?
    private var lastAttempt: TimeInterval?

    mutating func collect(_ events: [FileSystemEvent], root: String, now: TimeInterval) {
        for event in events where event.uncertaintyFlags != 0 &&
            event.flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0 {
            guard event.path.hasPrefix("/") else { continue }
            let path = PathRules.canonicalEventPath(PathRules.normalize(event.path), under: root)
            guard path != root, PathRules.contains(path, under: root) else { continue }
            if let lastHint, now - lastHint > Self.lifetime { paths.removeAll() }
            lastHint = now
            guard !paths.contains(where: { PathRules.contains(path, under: $0) }) else { continue }
            paths.removeAll { PathRules.contains($0, under: path) }
            if paths.count < 8 { paths.append(path) }
        }
    }

    mutating func take(now: TimeInterval, valid: (String) -> Bool) -> String? {
        guard let lastHint, now - lastHint <= Self.lifetime,
              now - (lastAttempt ?? -.infinity) >= Self.minimumInterval else { return nil }
        while !paths.isEmpty {
            let path = paths.removeFirst()
            if valid(path) {
                lastAttempt = now
                return path
            }
        }
        return nil
    }
}
