import Foundation
import SpaceHelperCore

// Run on an isolated .shidx copy, with its corresponding .delta if present.
// No watcher, file scan or checkpoint writer. Print only counts and process
// measurements, never names from the index. Each invocation measures one disk.
private struct Reading {
    let uptime = ProcessInfo.processInfo.systemUptime
    var info = rusage_info_v6()

    init() {
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0) }
        }
        precondition(result == 0)
    }

    func report(_ label: String, since earlier: Reading, store: IndexStore, check: (Int, UInt64, Int64)? = nil) throws {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let cpu = info.ri_user_time + info.ri_system_time - earlier.info.ri_user_time - earlier.info.ri_system_time
        var result: [String: Any] = [
            "phase": label, "records": store.recordCount, "indexBytes": store.residentIndexUsage,
            "elapsedMS": (uptime - earlier.uptime) * 1000,
            "cpuMS": Double(cpu) * Double(timebase.numer) / Double(timebase.denom) / 1e6,
            "footprint": info.ri_phys_footprint, "peak": info.ri_lifetime_max_phys_footprint,
            "read": info.ri_diskio_bytesread - earlier.info.ri_diskio_bytesread,
            "written": info.ri_diskio_byteswritten - earlier.info.ri_diskio_byteswritten,
            "logicalWrites": info.ri_logical_writes - earlier.info.ri_logical_writes,
            "wakeups": info.ri_interrupt_wkups - earlier.info.ri_interrupt_wkups,
            "energyMJ": Double(info.ri_energy_nj - earlier.info.ri_energy_nj) / 1e6
        ]
        if let check {
            result["entries"] = check.0
            result["identitySum"] = String(check.1)
            result["allocatedSum"] = String(check.2)
        }
        let data = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
        print(String(decoding: data, as: UTF8.self))
    }
}

private func list(_ store: IndexStore) -> (Int, UInt64, Int64) {
    var folders = [store.rootPath], count = 0, ids: UInt64 = 0, bytes: Int64 = 0
    for _ in 0..<60 {
        if folders.isEmpty { break }
        let directory = folders.removeFirst()
        autoreleasepool {
            let children = store.directoryContents(at: directory)
            count += children.count
            for row in children {
                ids &+= row.metadata.identity.fileID
                bytes &+= row.totals?.allocatedSize ?? Int64(bitPattern: row.metadata.allocatedSize)
            }
            if folders.count < 100 {
                folders.append(contentsOf: children.lazy.filter { $0.metadata.kind == .directory }.prefix(10).map(\.id))
            }
        }
    }
    return (count, ids, bytes)
}

private func run() throws {
    guard CommandLine.arguments.count == 2 else { throw POSIXError(.EINVAL) }
    let url = URL(fileURLWithPath: CommandLine.arguments[1])
    let snapshots = SnapshotStore()
    var before = Reading()
    let store = snapshots.store(from: try snapshots.load(from: url))
    try Reading().report("loaded", since: before, store: store)
    before = Reading()
    let expected = list(store)
    try Reading().report("listed", since: before, store: store, check: expected)
    before = Reading()
    store.trimIdleIndex()
    try Reading().report("trimmed", since: before, store: store)
    for phase in ["revisit", "repeat"] {
        before = Reading()
        precondition(list(store) == expected)
        try Reading().report(phase, since: before, store: store, check: expected)
    }
}
try run()
