import Darwin
import Foundation
@testable import SpaceHelperCore

// Supply a fixture directory containing startup.shidx, external.shidx, their
// .delta files and <role>/history.activity.json with its .recent and .segments.
// No monitoring, lookups of indexed paths or manual pressure. --session
// can create short-lived private clones in the fixture's tmp directory.
private func usage() -> rusage_info_v6 {
    var value = rusage_info_v6()
    let result = withUnsafeMutablePointer(to: &value) { pointer in
        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0)
        }
    }
    precondition(result == 0)
    return value
}

private func emit(_ values: [String: Any]) throws {
    let data = try JSONSerialization.data(withJSONObject: values, options: [.sortedKeys])
    print(String(decoding: data, as: UTF8.self))
    fflush(stdout)
}

private func inspect(_ folder: URL, session: Bool) throws {
    let roles = ["startup", "external"]
    let snapshots = SnapshotStore()
    var stores = [IndexStore]()
    var histories = [(SpaceActivity, Date)]()
    var checks = [String: [Int64]]()

    func measure(_ phase: String, _ body: () throws -> Void) throws {
        let before = usage()
        let start = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        let cpu = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
        try autoreleasepool(invoking: body)
        let elapsed = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - start
        let cost = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - cpu
        var heap = malloc_statistics_t()
        malloc_zone_statistics(nil, &heap)
        let now = usage()
        try emit([
            "phase": phase, "wall": Double(elapsed) / 1e6, "cpu": Double(cost) / 1e6,
            "foot": now.ri_phys_footprint, "peak": now.ri_lifetime_max_phys_footprint,
            "rss": now.ri_resident_size, "used": heap.size_in_use, "heap": heap.size_allocated,
            "read": now.ri_diskio_bytesread - before.ri_diskio_bytesread,
            "write": now.ri_diskio_byteswritten - before.ri_diskio_byteswritten,
            "logical": now.ri_logical_writes - before.ri_logical_writes,
            "rows": stores.map(\.recordCount), "columns": stores.map(\.residentIndexUsage),
            "cache": ActivitySegment.cache.usage
        ])
    }

    try measure("initial") {}
    for role in roles {
        var opened: OpenedSnapshot?
        let path = folder.appendingPathComponent(role + ".shidx")
        try measure("open-" + role) {
            let snapshot = try snapshots.open(path)
            stores.append(snapshot.store)
            opened = snapshot
        }
        try measure("delta-" + role) {
            guard let snapshot = opened, let log = try SnapshotDeltaLog.read(beside: path), log.discardedBytes == 0 else {
                throw SnapshotDelta.Failure.invalidEnvelope
            }
            let restored = snapshots.restore(snapshot)
            guard restored.lastEventID == log.last.eventID, restored.checkpointID == log.last.checkpointID,
                  restored.store.recordCount == log.last.recordCount else {
                throw SnapshotDelta.Failure.recordCountMismatch
            }
            opened = nil
        }
    }
    for (role, store) in zip(roles, stores) {
        try measure("sharing-" + role) {
            // Use saved evidence for mixed families. Never stat an indexed path.
            guard store.buildCloneReferences(lookup: { _ in nil }) else { throw CancellationError() }
        }
    }
    try measure("browse") {
        for (role, store) in zip(roles, stores) { checks[role] = browse(store) }
    }
    for (role, store) in zip(roles, stores) {
        try measure("history-" + role) {
            let path = folder.appendingPathComponent(role + "/history.activity.json")
            let loaded: StoredChangeHistory?
            if session {
                let writer = ChangeHistoryStore.Writer(temporaryDirectory: folder.appendingPathComponent("tmp"))
                loaded = writer.prepare(path).history
            } else {
                loaded = ChangeHistoryStore.load(from: path)
            }
            guard let saved = loaded?.activity, saved.root == store.rootPath else {
                throw HistoryFormatError.invalidManifest
            }
            let activity = SpaceActivity(root: saved.root, now: saved.saved)
            guard activity.restore(saved, scope: saved.scope, fileSystemVolumeUUID: saved.fileSystemVolumeUUID,
                                   eventID: saved.eventID, records: saved.records, allocated: saved.allocated) == .exact
            else { throw HistoryFormatError.invalidManifest }
            histories.append((activity, saved.saved))
            var seen = Set<ObjectIdentifier>(), bytes = 0, hot = 0, backed = 0
            func count(_ bucket: ActivityBucket) {
                if let part = bucket.cold ?? bucket.version.segment {
                    if seen.insert(ObjectIdentifier(part)).inserted {
                        bytes += part.byteCount
                        if part.isFileBacked { backed += part.byteCount }
                    }
                } else { hot += bucket.paths.count }
            }
            saved.hours.values.forEach(count)
            saved.minutes.values.forEach(count)
            saved.boundaries?.closed.values.forEach { $0.values.forEach(count) }
            if session { try emit(["storage": role, "fileBacked": backed, "inMemory": bytes - backed]) }
            checks["history-" + role] = [seen.count, bytes, hot, saved.gaps.count].map(Int64.init)
        }
    }
    func reports(_ interval: Double) -> [Int64] {
        histories.flatMap { history, now in
            [false, true].flatMap { paths -> [Int64] in
                let report = history.report(directory: history.root, interval: interval, now: now,
                                            includeTrend: true, byPath: paths)
                return [report.net, report.correction, Int64(report.children.count), report.gap ? 1 : 0]
            }
        }
    }
    try measure("hour") { checks["hour"] = reports(3600) }
    try measure("trim") { for store in stores { store.trimIdleIndex(pack: false) } }
    try measure("pack") { for store in stores { store.trimIdleIndex() } }
    for phase in ["cold", "warm"] {
        try measure(phase) {
            for (role, store) in zip(roles, stores) { precondition(browse(store) == checks[role]) }
        }
    }
    try measure("day") {
        precondition(reports(3600) == checks["hour"])
        checks["day"] = reports(86400)
    }
    try measure("idle") { for store in stores { store.trimIdleIndex() } }
    try measure("releaseHistory") { histories.removeAll() }
    try measure("releaseIndex") { stores.removeAll() }
    try emit(["checks": checks])
}

private func browse(_ store: IndexStore) -> [Int64] {
    var folders = [store.rootPath]
    var count: Int64 = 0, names: UInt64 = 0, ids: UInt64 = 0, raw: Int64 = 0, unique: Int64 = 0
    for _ in 0..<60 where !folders.isEmpty {
        let path = folders.removeFirst()
        autoreleasepool {
            let rows = store.directoryContents(at: path)
            count += Int64(rows.count)
            for row in rows {
                let id = row.metadata.identity.fileID
                ids &+= id
                names &+= row.id.utf8.reduce(id) { $0 &* 31 &+ UInt64($1) }
                raw &+= row.totals?.allocatedSize ?? Int64(bitPattern: row.metadata.allocatedSize)
                unique &+= row.totals?.uniqueAllocatedSize ?? 0
            }
            if folders.count < 100 {
                folders.append(contentsOf: rows.lazy.filter { $0.metadata.kind == .directory }.prefix(10).map(\.id))
            }
        }
    }
    return [count, Int64(bitPattern: names), Int64(bitPattern: ids), raw, unique]
}

// --session exercises the long-lived writer. Create a private tmp
// directory (mode 0700) on the same test volume for mapping eligibility.
let session = CommandLine.arguments.count == 3 && CommandLine.arguments[2] == "--session"
guard CommandLine.arguments.count == 2 || session else { throw POSIXError(.EINVAL) }
try inspect(URL(fileURLWithPath: CommandLine.arguments[1]), session: session)
