import CoreServices
import Darwin
import Foundation
import os

/// Continuous time advances during sleep, uptime doesn't. Sample both on
/// existing callbacks so the headless service doesn't need a power assertion,
/// a timer or a window server. Wall-clock changes aren't file activity.
struct VolumeInstant: Sendable {
    let uptime: Double
    let elapsed: Double
    static var now: Self {
        let awake = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let continuous = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        return Self(uptime: Double(awake) / 1e9, elapsed: Double(continuous) / 1e9)
    }
    func slept(since earlier: Self) -> Bool {
        (elapsed - earlier.elapsed) - (uptime - earlier.uptime) > 0.5
    }
}

/// One per external stream, never shared between mounts or reopened sessions.
/// Only discretionary work consumes this signal. In particular it is not
/// evidence that an index is current, or that the hardware is asleep.
final class VolumeActivity: Sendable {
    private struct State {
        var previous: VolumeInstant
        var lastChange: VolumeInstant?
        var settleUntil = 0.0

        mutating func advance(_ now: VolumeInstant) {
            if now.slept(since: previous) {
                lastChange = nil
                settleUntil = now.uptime + 30
            }
            previous = now
        }
    }

    private let state: OSAllocatedUnfairLock<State>

    init(now: VolumeInstant = .now) {
        state = OSAllocatedUnfairLock(initialState: State(previous: now))
    }

    func reset() {
        state.withLock { $0.lastChange = nil }
    }

    @discardableResult
    func observe(_ events: [FileSystemEvent], replaying: Bool, after cursor: UInt64,
                 received: VolumeInstant, now: VolumeInstant = .now) -> Bool {
        var replay = replaying
        for event in events {
            if event.flags & UInt32(kFSEventStreamEventFlagHistoryDone) != 0 {
                replay = false
                continue
            }
            guard !replay, event.eventID > cursor, !event.isUnconfirmed, event.uncertaintyFlags == 0,
                  event.flags & UInt32(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved |
                    kFSEventStreamEventFlagItemInodeMetaMod | kFSEventStreamEventFlagItemRenamed |
                    kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemFinderInfoMod |
                    kFSEventStreamEventFlagItemChangeOwner | kFSEventStreamEventFlagItemXattrMod) != 0 else { continue }
            return state.withLock {
                $0.advance(now)
                guard !now.slept(since: received) else { return false }
                $0.lastChange = received
                return true
            }
        }
        return false
    }

    /// An observation can authorize several maintenance tasks, but a sampler
    /// must be able to distinguish a new change from the same activity window.
    func recentChangeUptime(at now: VolumeInstant = .now, within interval: TimeInterval) -> TimeInterval? {
        state.withLock {
            $0.advance(now)
            guard let change = $0.lastChange, now.uptime >= $0.settleUntil,
                  now.elapsed - change.elapsed < interval else { return nil }
            return change.uptime
        }
    }

    func allowsWork(at now: VolumeInstant = .now) -> Bool {
        recentChangeUptime(at: now, within: 60) != nil
    }
}
