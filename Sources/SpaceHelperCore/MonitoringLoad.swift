import Darwin
import Foundation

/// Machine signals are shared by the app's writable locations. Values are
/// rates over a sample interval, not cumulative times or per-device reads.
struct MonitoringLoad {
    enum Level: Int, Comparable, Sendable {
        case normal, busy, overloaded
        static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }

    struct Sample {
        var loadPerCPU: Double = 0
        var runnable: Double = 0
        var pageWait: Double = 0
        var ioMiBPerSecond: Double = 0
        var thermal: ProcessInfo.ThermalState = .nominal

        var level: Level {
            if thermal == .critical || loadPerCPU >= 3 || runnable >= 4 || pageWait >= 1 {
                return .overloaded
            }
            if thermal == .serious || loadPerCPU >= 1.5 || runnable >= 1 ||
                pageWait >= 0.2 || ioMiBPerSecond >= 128 { return .busy }
            return .normal
        }
    }

    struct Counters {
        let uptime: TimeInterval
        let runnable: UInt64
        let pageWait: UInt64
        let bytes: UInt64

        func rates(since prior: Self, secondsPerTick: Double) -> Sample {
            let elapsed = uptime - prior.uptime
            guard elapsed > 0, elapsed <= 90, runnable >= prior.runnable,
                  pageWait >= prior.pageWait, bytes >= prior.bytes else { return Sample() }
            return Sample(runnable: Double(runnable - prior.runnable) * secondsPerTick / elapsed,
                          pageWait: Double(pageWait - prior.pageWait) * secondsPerTick / elapsed,
                          ioMiBPerSecond: Double(bytes - prior.bytes) / 1_048_576 / elapsed)
        }
    }

    // No volume enumeration or I/O probes. Called by the existing maintenance
    // tick, including when the window is closed. Never on the event callback.
    static func read(at now: TimeInterval, previous: Counters?) -> (Sample, Counters?) {
        var load = 0.0
        let valid = getloadavg(&load, 1) == 1
        var usage = rusage_info_v6()
        let success = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0) == 0
            }
        }
        var sample = Sample()
        var current: Counters?
        if success {
            let counters = Counters(uptime: now, runnable: usage.ri_runnable_time,
                                    pageWait: usage.ri_page_wait_time_mach,
                                    bytes: usage.ri_diskio_bytesread &+ usage.ri_diskio_byteswritten)
            var scale = mach_timebase_info_data_t()
            if let previous, mach_timebase_info(&scale) == KERN_SUCCESS, scale.denom > 0 {
                sample = counters.rates(since: previous, secondsPerTick: Double(scale.numer) / Double(scale.denom) / 1e9)
            }
            current = counters
        }
        let info = ProcessInfo.processInfo
        sample.loadPerCPU = valid ? load / Double(max(1, info.activeProcessorCount)) : 0
        sample.thermal = info.thermalState
        return (sample, current)
    }

    private(set) var level = Level.normal
    private var quietSince: TimeInterval?
    private var lastObservation = -Double.infinity

    /// A slow volume can postpone optional work, but cannot on its own
    /// impose the longest delay on another disk's live updates.
    mutating func observe(_ sample: Sample, backlog: Bool, now: TimeInterval) {
        guard now >= lastObservation else { return }
        if now - lastObservation > 90 { quietSince = nil }
        lastObservation = now
        let next = max(sample.level, backlog ? .busy : .normal)
        if next >= level {
            level = next
            quietSince = nil
        } else if let since = quietSince {
            if now - since >= 15 {
                level = level == .overloaded ? .busy : .normal
                quietSince = nil
            }
        } else {
            quietSince = now
        }
    }
}
