import Foundation

public enum ActivitySource: String, Codable, Sendable {
    case live, replay, calibration, coverage, recovery, allocationProbe, restricted
}

/// Deltas are inclusive at each path. Parent totals remain usable when fine detail is compacted.
public struct ActivityBucket: Codable, Sendable {
    var paths: [String: Int64] = [:]
    var sources: [String: [String: Int64]] = [:]
    var limited = false

    // In-memory identity only. A window keeps a reference while it can
    // reuse this bucket, including when two sibling deltas cancel out.
    fileprivate final class Version: Sendable {}
    fileprivate var version = Version()

    private var childrenByParent: [String: [String]] = [:]
    var detail: HourDetail?
    private enum CodingKeys: CodingKey { case paths, sources, limited, detail }

    init() {}
    public init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        paths = try data.decode([String: Int64].self, forKey: .paths)
        sources = try data.decode([String: [String: Int64]].self, forKey: .sources)
        limited = try data.decode(Bool.self, forKey: .limited)
        detail = try data.decodeIfPresent(HourDetail.self, forKey: .detail)
        rebuildChildIndex()
    }

    private mutating func rebuildChildIndex() {
        childrenByParent.removeAll(keepingCapacity: true)
        for path in paths.keys { linkPath(path) }
    }

    // A single move can cancel out in every ancestor. Link the missing
    // intermediate nodes without adding synthetic changes to saved history.
    private mutating func linkPath(_ path: String) {
        var child = path
        while let parent = PathRules.parentOfNormalizedPath(child) {
            let linked = paths[parent] != nil || childrenByParent[parent] != nil
            childrenByParent[parent, default: []].append(child)
            if linked { break }
            child = parent
        }
    }

    func children(of path: String) -> [String] { childrenByParent[path] ?? [] }

    // Continuous restricted samples are live observations with a source label.
    // Replay, reconciliation and sparse-file probes remain outside live rates.
    func correction(_ path: String) -> Int64 {
        sources.reduce(0) { $0 + ($1.key == ActivitySource.restricted.rawValue ? 0 : ($1.value[path] ?? 0)) }
    }

    mutating func add(_ path: String, bytes: Int64, source: ActivitySource, chartOffset: Int? = nil) {
        if !isKnownUniquelyReferenced(&version) { version = Version() }
        let level: Int64
        if let index = paths.index(forKey: path) {
            level = paths.values[index] + bytes
            paths.values[index] = level
        } else {
            if childrenByParent[path] == nil { linkPath(path) }
            level = bytes
            paths[path] = level
        }
        if let chartOffset {
            if detail == nil { detail = HourDetail() }
            detail?.record(path, offset: chartOffset, level: level)
        }
        if source != .live { sources[source.rawValue, default: [:]][path, default: 0] += bytes }
    }

    mutating func compact(root: String, limit: Int) {
        guard paths.count > limit * 2 else { return }
        version = Version()
        // Rank once per entry. Sorting must not derive parents or look up
        // dictionary values on every comparison.
        let direct = Set(children(of: root))
        var ranked = paths.map { path, bytes in
            (path: path, top: path == root || direct.contains(path), magnitude: bytes.magnitude)
        }
        ranked.sort {
            if $0.top != $1.top { return $0.top }
            return $0.magnitude == $1.magnitude ? $0.path < $1.path : $0.magnitude > $1.magnitude
        }
        var kept: Set<String> = [root]
        var parents: [String] = []
        for entry in ranked {
            if kept.count == limit { break }
            parents.removeAll(keepingCapacity: true)
            var item = entry.path
            while !kept.contains(item) {
                parents.append(item)
                guard kept.count + parents.count <= limit, item != root, let parent = PathRules.parentOfNormalizedPath(item) else { break }
                item = parent
            }
            if kept.count + parents.count <= limit { kept.formUnion(parents) }
        }
        paths = paths.filter { kept.contains($0.key) }
        sources = sources.mapValues { values in values.filter { kept.contains($0.key) } }
        rebuildChildIndex()
        limited = true
    }
}

struct MonitoringGap: Codable, Sendable {
    var start: Date
    var end: Date
}

private struct StoppedActivity: Codable, Sendable {
    var started: Date
    var seconds: [Int: ActivityBucket]
    var session: ActivityBucket
    var startMinute: ActivityBucket?
}

public struct ActivityArchive: Codable, Sendable {
    var root: String
    var scope: [String]
    var fileSystemVolumeUUID: String?
    var began: Date
    var saved: Date
    var hours: [Int: ActivityBucket]
    var minutes: [Int: ActivityBucket]
    var gaps: [MonitoringGap]
    var unavailable: [Int: Set<String>]
    var eventID: UInt64
    var records: Int
    var allocated: Int64
    fileprivate var stopped: StoppedActivity?

    public var hour: Int { Int(saved.timeIntervalSince1970) / 3600 }
    public var hasClosedHours: Bool { hours.keys.contains { $0 < hour } }

    // The app only appends live observations to the current hour. A retention
    // change, clear, import or new session invalidates this optimization.
    public func recentOnly() -> Self {
        var recent = self
        recent.hours = hours.filter { $0.key >= hour }
        return recent
    }

    public func addingClosedHours(from base: Self) -> Self? {
        guard base.root == root, base.scope == scope, base.fileSystemVolumeUUID == fileSystemVolumeUUID,
              base.began == began, base.saved <= saved, base.hour == hour else { return nil }
        var merged = self
        for (key, value) in base.hours where key < hour { merged.hours[key] = value }
        return merged
    }
}

public struct ActivityTrendPoint: Codable, Equatable, Sendable {
    public let date: Date
    public let deltaBytes: Int64
    public let netBytes: Int64
}

public struct ActivityTrend: Codable, Equatable, Sendable {
    public let from: Date
    public let through: Date
    public let resolution: Int
    public let points: [ActivityTrendPoint]
    public let gaps: [Range<Date>]

    // Use the displayed buckets immediately while the full history is in flight.
    // Only mark the portion outside this buffer as missing.
    package func preview(in range: ClosedRange<Date>) -> (trend: ActivityTrend, scale: ClosedRange<Double>) {
        var missing = gaps
        if range.lowerBound < from { missing.append(range.lowerBound..<min(range.upperBound, from)) }
        if range.upperBound > through { missing.append(max(range.lowerBound, through)..<range.upperBound) }
        let buffer = ActivityTrendHistory(earliest: from, through: through,
            secondsFrom: resolution == 1 ? .distantPast : .distantFuture,
            minutesFrom: resolution <= 60 ? .distantPast : .distantFuture,
            points: points, gaps: missing)
        return buffer.window(range)
    }
}

/// Immutable, single-directory data for one trip through the history chart.
public struct ActivityTrendHistory: Codable, Sendable {
    public let earliest: Date
    public let through: Date
    let secondsFrom: Date
    let minutesFrom: Date
    let points: [ActivityTrendPoint]
    let gaps: [Range<Date>]

    private func firstPoint(after date: Date) -> Int {
        var low = 0
        var high = points.count
        while low < high {
            let middle = (low + high) / 2
            if points[middle].date <= date { low = middle + 1 }
            else { high = middle }
        }
        return low
    }

    public func window(_ range: ClosedRange<Date>) -> (trend: ActivityTrend, scale: ClosedRange<Double>) {
        let start = range.lowerBound
        let end = range.upperBound
        let first = start <= earliest ? 0 : firstPoint(after: start)
        let last = firstPoint(after: end)
        let baseline = first == 0 ? 0 : points[first - 1].netBytes
        let visible = points[first..<last].map {
            ActivityTrendPoint(date: $0.date, deltaBytes: $0.deltaBytes, netBytes: $0.netBytes - baseline)
        }
        let interruptions = gaps.compactMap { gap -> Range<Date>? in
            let lower = max(start, gap.lowerBound)
            let upper = min(end, gap.upperBound)
            return lower < upper ? lower..<upper : nil
        }
        let resolution = start >= secondsFrom ? 1 : start >= minutesFrom ? 60 : 3600
        let trend = ActivityTrend(from: start, through: end, resolution: resolution,
                                  points: visible, gaps: interruptions)

        // Fade extrema into the scale before they enter the plot. A step's
        // previous level ends at its date, its new level starts there.
        let margin = max(1, end.timeIntervalSince(start) * 0.25)
        var low = 0.0
        var high = 0.0
        func include(_ level: Int64, weight: Double = 1) {
            let value = Double(level - baseline) * weight
            low = min(low, value)
            high = max(high, value)
        }
        for point in points[first..<last] { include(point.netBytes) }
        for index in points.indices[..<first].reversed() {
            let distance = start.timeIntervalSince(points[index].date)
            guard distance < margin else { break }
            include(index == 0 ? 0 : points[index - 1].netBytes, weight: 1 - distance / margin)
        }
        for point in points[last...] {
            let distance = point.date.timeIntervalSince(end)
            guard distance < margin else { break }
            include(point.netBytes, weight: 1 - distance / margin)
        }
        return (trend.sampled(width: 1440), low...high)
    }
}

public struct ActivityReport: Codable, Sendable {
    public var net: Int64 = 0
    public var sources: [String: Int64] = [:]
    public var correction: Int64 = 0
    public var rootSession: Int64 = 0
    public var rootRate: Double = 0
    public var directoryRate: Double = 0
    public var children: [String: Int64] = [:]
    public var trend: ActivityTrend?
    public var complete = true
    public var limited = false
    public var resolution = 1
    public var from = Date.distantPast
    public var gap = false
    public var incompleteCoverage = false
}

/// An inclusive history tree, assembled once outside the index read lock.
package struct DirectoryActivityWindow: Sendable {
    fileprivate var directory: String
    package var net: Int64 { totals[directory] ?? 0 }
    fileprivate var pathCount: Int { totals.count }
    fileprivate var identity = UUID()
    private var totals: [String: Int64] = [:]
    private var children: [String: [String]] = [:]

    fileprivate init(directory: String) { self.directory = directory }

    fileprivate mutating func merge(_ buckets: ArraySlice<ActivityBucket>) {
        guard !buckets.isEmpty else { return }
        identity = UUID()
        for bucket in buckets {
            totals[directory, default: 0] += bucket.paths[directory] ?? 0
            var stack = [directory]
            while let parent = stack.popLast() {
                if Task.isCancelled { return }
                for child in bucket.children(of: parent) {
                    if totals[child] == nil { children[parent, default: []].append(child) }
                    totals[child, default: 0] += bucket.paths[child] ?? 0
                    if !bucket.children(of: child).isEmpty { stack.append(child) }
                }
            }
        }
    }

    package struct Entry: Equatable, Sendable {
        package let delta: Int64
        package var remainder = false
        // Only changed, currently indexed files not owned by another row.
        package var remainingTotals: DirectoryTotals? = nil
    }

    struct Query: Equatable {
        let window: UUID
        let directory: String
        let minimum: UInt64
        let smart: Bool
        let depth: Int?
        let revision: UInt64
    }

    /// Resolve ownership before filtering by sign. A child contributes either
    /// its displayed rows or its unassigned balance, never its inclusive total twice.
    package func locate(in store: IndexStore, minimum: UInt64, smart: Bool = true,
                        maxDepth: Int? = nil) -> [String: Entry] {
        guard PathRules.contains(directory, under: store.rootPath) else { return [:] }
        var cursor = directory
        while true {
            if store.accessDenied(at: cursor) { return [:] }
            guard cursor != store.rootPath, let parent = PathRules.parentOfNormalizedPath(cursor) else { break }
            cursor = parent
        }
        let query = Query(window: identity, directory: directory, minimum: minimum,
                          smart: smart, depth: maxDepth, revision: store.revision)
        if let hit = store.activityResults.first(where: { $0.query == query }) { return hit.rows }
        func qualifies(_ n: Int64) -> Bool { n != 0 && n.magnitude >= minimum }
        struct Branch {
            var listed: Int64 = 0
            var count = 0
            var single: String?
            var files: Int64 = 0
            var fileStart = 0
            var deferredStart = 0
            var childNet: Int64 = 0
            var smallPeers = 0
            var mixed = false
        }
        var output = [String: Entry]()
        var branches = [String: Branch]()
        guard let root = store.activityRoot(at: directory) else { return [:] }
        // The deepest qualifying directory must qualify on its own net.
        // Mark its ancestors even if they net to zero. Outside those chains
        // no descendant can claim a row, so defer file reads until a visible
        // remainder needs them. The scope root always checks its direct files.
        var ancestors = Set<String>()
        if minimum > 0 {
            for (path, delta) in totals where qualifies(delta) && path != directory {
                guard PathRules.contains(path, under: directory) else { continue }
                var parent = PathRules.parentOfNormalizedPath(path)
                while let key = parent, key != directory, ancestors.insert(key).inserted {
                    parent = PathRules.parentOfNormalizedPath(key)
                }
            }
        }
        let limit = maxDepth ?? Int.max
        // Postorder keeps each branch's unclaimed files and skipped directories
        // contiguous. Only expand the latter if a remainder owns them.
        var files = [IndexStore.ActivityNode]()
        var deferred = [(String, IndexStore.ActivityNode, Int)]()
        func remainingSizes(_ branch: Branch) -> DirectoryTotals? {
            while deferred.count > branch.deferredStart {
                if Task.isCancelled { return nil }
                let (parent, current, level) = deferred.removeLast()
                guard level < limit, !store.accessDenied(at: parent) else { continue }
                for child in children[parent] ?? [] {
                    let changed = (totals[child] ?? 0) != 0
                    guard changed || children[child] != nil,
                          let next = store.activityChild(child, of: current) else { continue }
                    if next.kind == .directory {
                        deferred.append((child, next, level + 1))
                    } else if next.kind == .file, changed, !store.accessDenied(at: child) {
                        files.append(next)
                    }
                }
            }
            guard files.count > branch.fileStart else { return nil }
            return store.activityFileTotals(files[branch.fileStart...])
        }
        var stack = [(directory, root, 0, false)]
        while let (path, node, depth, visited) = stack.popLast() {
            if Task.isCancelled { return [:] }
            let delta = totals[path] ?? 0
            if !visited {
                branches[path, default: Branch()].fileStart = files.count
                branches[path, default: Branch()].deferredStart = deferred.count
                stack.append((path, node, depth, true))
                guard depth < limit, !store.accessDenied(at: path) else { continue }
                if depth > 0, minimum > 0, !ancestors.contains(path) {
                    if depth > 1, !qualifies(delta), children[path] != nil {
                        deferred.append((path, node, depth))
                    }
                    continue
                }
                for child in children[path] ?? [] {
                    let change = totals[child] ?? 0
                    if change == 0 && children[child] == nil { continue }
                    guard let next = store.activityChild(child, of: node) else { continue }
                    if next.kind == .directory {
                        branches[path, default: Branch()].childNet += change
                        stack.append((child, next, depth + 1, false))
                    } else if next.kind == .file, change != 0, !store.accessDenied(at: child) {
                        // Files of either sign belong to the containing directory.
                        // Apply the threshold only after adding their net changes.
                        branches[path, default: Branch()].files += change
                        files.append(next)
                    }
                }
                continue
            }
            var branch = branches.removeValue(forKey: path) ?? Branch()
            let remaining = delta - branch.listed
            // At the scope root only attribute identifiable direct files.
            // Missing paths and unrelated small branches stay in the unlisted balance.
            if depth == 0 {
                if qualifies(branch.files) {
                    output[path] = Entry(delta: branch.files, remainder: true, remainingTotals: remainingSizes(branch))
                }
                continue
            }
            // Keep separate qualifying branches and opposite signs. Group a
            // dispersed set of small siblings when no one branch dominates.
            if smart, branch.count == 1, let single = branch.single, let row = output[single],
               branch.smallPeers >= 2, !branch.mixed, branch.files == 0, branch.childNet == delta,
               qualifies(delta), (row.delta > 0) == (delta > 0),
               Double(row.delta.magnitude) < 0.7 * Double(delta.magnitude) {
                output.removeValue(forKey: single)
                output[path] = Entry(delta: delta)
                branch.listed = delta
                branch.single = path
            } else if qualifies(remaining) {
                let remainder = branch.count > 0
                output[path] = Entry(delta: remaining, remainder: remainder,
                                     remainingTotals: remainder ? remainingSizes(branch) : nil)
                branch.listed = delta
                branch.count += 1
                branch.single = path
            }
            guard let parent = PathRules.parentOfNormalizedPath(path) else { continue }
            var up = branches[parent] ?? Branch()
            if output[path] != nil || parent == directory {
                files.removeSubrange(branch.fileStart...)
                deferred.removeSubrange(branch.deferredStart...)
            }
            up.listed += branch.listed
            up.count += branch.count
            if branch.count == 1 { up.single = branch.single }
            if branch.count == 0 && delta != 0 { up.smallPeers += 1 }
            if delta != 0 && (delta > 0) != ((totals[parent] ?? 0) > 0) { up.mixed = true }
            branches[parent] = up
        }
        if !Task.isCancelled, output.count <= 4096 {
            store.activityResults.removeAll { $0.query.revision != query.revision || $0.query.window != identity }
            if store.activityResults.count >= 8 { store.activityResults.removeFirst() }
            store.activityResults.append((query, output))
        }
        return output
    }
}

public final class SpaceActivity: @unchecked Sendable {
    private let lock = NSLock()
    private let root: String
    private var started: Date
    private var session = ActivityBucket()
    private var seconds: [Int: ActivityBucket] = [:]
    private var minutes: [Int: ActivityBucket] = [:]
    private var archivedStartMinute: ActivityBucket?
    private var lastSecond = Int.min
    private var hours: [Int: ActivityBucket] = [:]
    private var gaps: [MonitoringGap] = []
    private var unavailable: [Int: Set<String>] = [:]
    private var currentIssues: Set<String> = []
    private var issuesSince: Int?
    private var began: Date
    private var retentionDays = 7
    private var skipStartupCorrections = false
    private var hasShortHistory = true
    private var revision: UInt64 = 0
    // Session-only baselines. Never infer a delta across a restart or opt-out.
    private var restrictedBaselines: [String: (bytes: Int64, indexed: Int64, date: Date, inode: UInt64, generation: UInt64?)] = [:]
    public var persistenceRevision: UInt64 { lock.withLock { revision } }
    public var shortHistoryAvailable: Bool { lock.withLock { hasShortHistory } }

    func establishBaseline(now: Date = Date()) {
        lock.withLock {
            liveCache = nil
            if began == started { began = now }
            started = now
            archivedStartMinute = minutes[Int(now.timeIntervalSince1970) / 60]
        }
    }

    public func setRetention(days: Int) {
        lock.withLock {
            let next = min(365, max(1, days))
            if next != retentionDays { revision &+= 1 }
            retentionDays = next
            prune(at: Int(Date().timeIntervalSince1970))
        }
    }

    private func prune(at second: Int) {
        let cutoff = second / 3600 - retentionDays * 24
        hours = hours.filter { $0.key >= cutoff }
        for hour in hours.keys where hours[hour]?.detail != nil {
            let age = second / 3600 - hour
            if age > 168 { hours[hour]?.detail = nil }
            else if age >= 2 {
                let step = age >= 25 ? 1800 : age >= 7 ? 240 : age >= 4 ? 120 : 60
                if hours[hour]!.detail!.precision < step { hours[hour]?.detail?.compact(to: step) }
            }
        }
        unavailable = unavailable.filter { $0.key >= cutoff }
        gaps.removeAll { Int($0.end.timeIntervalSince1970) / 3600 < cutoff }
        minutes = minutes.filter { $0.key >= second / 60 - 60 }
    }

    func setIssues(_ paths: Set<String>, now: Date = Date()) {
        lock.withLock {
            let hour = Int(now.timeIntervalSince1970) / 3600
            retainIssues(through: hour)
            if currentIssues != paths { revision &+= 1 }
            currentIssues = paths
            issuesSince = hour
        }
    }

    private func retainIssues(through hour: Int) {
        guard let since = issuesSince, since <= hour, !currentIssues.isEmpty else { return }
        let paths = currentIssues.count > 128 ? Set([root]) : currentIssues
        for key in max(since, hour - retentionDays * 24)...hour {
            unavailable[key, default: []].formUnion(paths)
            if unavailable[key]!.count > 128 { unavailable[key] = [root] }
        }
        issuesSince = hour
    }

    public func archive(scope: [String], fileSystemVolumeUUID: String? = nil, eventID: UInt64,
                        records: Int, allocated: Int64, now: Date = Date(), stopped: Bool = false) -> ActivityArchive {
        lock.withLock {
            let second = Int(now.timeIntervalSince1970)
            retainIssues(through: second / 3600)
            prune(at: second)
            return ActivityArchive(root: root, scope: scope, fileSystemVolumeUUID: fileSystemVolumeUUID, began: began, saved: now,
                                   hours: hours, minutes: minutes, gaps: gaps, unavailable: unavailable,
                                   eventID: eventID, records: records, allocated: allocated,
                                   stopped: stopped ? StoppedActivity(started: started, seconds: seconds,
                                                                      session: session, startMinute: archivedStartMinute) : nil)
        }
    }

    public func restore(_ archive: ActivityArchive, scope: [String], fileSystemVolumeUUID: String? = nil,
                        eventID: UInt64, records: Int, allocated: Int64, stopped: Bool = false) {
        lock.withLock {
            hasShortHistory = !stopped
            guard archive.root == root, archive.began <= archive.saved else { return }
            let sameJournalScope = archive.scope == scope
            if let savedVolumeUUID = archive.fileSystemVolumeUUID, let fileSystemVolumeUUID {
                // The first scope entry identifies the FSEvents journal. The rest are exclusions.
                guard savedVolumeUUID == fileSystemVolumeUUID,
                      archive.scope.dropFirst() == scope.dropFirst() else { return }
            } else {
                guard sameJournalScope else { return }
            }
            liveCache = nil
            lastSecond = Int.min
            began = archive.began
            hours = archive.hours
            minutes = archive.minutes
            archivedStartMinute = minutes[Int(started.timeIntervalSince1970) / 60]
            gaps = archive.gaps
            unavailable = archive.unavailable
            if archive.saved < started {
                gaps.append(MonitoringGap(start: archive.saved, end: started))
                if gaps.count > 1024 {
                    let combined = MonitoringGap(start: gaps[0].start, end: gaps[1].end)
                    gaps.replaceSubrange(0..<2, with: [combined])
                }
            }
            skipStartupCorrections = !sameJournalScope || archive.eventID != eventID
                || archive.records != records || archive.allocated != allocated
            prune(at: Int(started.timeIntervalSince1970))
            // A normal launch starts a new live session. Only a matching, frozen
            // index may rehydrate the previous session and its second buckets.
            if stopped, !skipStartupCorrections, let frozen = archive.stopped,
               archive.saved == started, frozen.started <= archive.saved {
                started = frozen.started
                seconds = frozen.seconds
                session = frozen.session
                archivedStartMinute = frozen.startMinute
                hasShortHistory = true
            }
        }
    }

    func caughtUp() { lock.withLock { skipStartupCorrections = false } }

    public func clear(now: Date = Date()) {
        lock.withLock {
            restrictedBaselines.removeAll()
            revision &+= 1
            began = now
            started = now
            session = ActivityBucket()
            archivedStartMinute = nil
            minutes = [:]; seconds = [:]; hours = [:]; gaps = []; unavailable = [:]
            issuesSince = Int(now.timeIntervalSince1970) / 3600
        }
    }

    /// Legacy samples only described visited directories. Keep their measured differences at
    /// their original paths without propagating them again through separately sampled ancestors.
    public func importLegacy(path: String, delta: Int64, date: Date) {
        lock.withLock {
            guard date <= started, started.timeIntervalSince(date) <= Double(retentionDays * 86400),
                  PathRules.contains(path, under: root) else { return }
            let hour = Int(date.timeIntervalSince1970) / 3600
            revision &+= 1
            began = min(began, date)
            hours[hour, default: ActivityBucket()].add(path, bytes: delta, source: .live)
            hours[hour]?.compact(root: root, limit: 1024)
            hours[hour]?.limited = true
        }
    }

    public init(root: String, now: Date = Date(), stopped: Bool = false) {
        self.root = root
        hasShortHistory = !stopped
        started = now
        began = now
    }

    func modificationPredatesSession(_ record: FileMetadata) -> Bool {
        let modifiedAt = Date(timeIntervalSince1970: Double(record.modificationSeconds)
                              + Double(record.modificationNanoseconds) / 1_000_000_000)
        return lock.withLock { modifiedAt < started }
    }

    package func retainRestrictedBaselines(_ paths: Set<String>) {
        lock.withLock {
            restrictedBaselines = restrictedBaselines.filter { paths.contains($0.key) }
        }
    }

    /// Consume a supplement once, in the batch which replaces it with ordinary
    /// rows. The old visible total was indexed + bytes. A partial measurement
    /// or a different directory cannot establish a comparable before value.
    func handoffAdjustment(path: String, inode: UInt64, allocated: Int64, complete: Bool) -> Int64? {
        lock.withLock {
            guard let prior = restrictedBaselines.removeValue(forKey: path) else { return nil }
            guard complete, prior.generation == nil, prior.inode == inode,
                  Date().timeIntervalSince(prior.date) <= 60 else {
                return allocated - prior.indexed
            }
            return prior.bytes
        }
    }

    /// Only the part missing from the ordinary index contributes to activity.
    /// An unavailable sample is not zero. A long interruption starts a new baseline.
    package func observeRestricted(path: String, measured: Int64, indexed: Int64, inode: UInt64 = 0,
                                   partialGeneration: UInt64? = nil, now: Date = Date()) {
        guard measured >= 0, indexed >= 0, path != root, PathRules.contains(path, under: root) else { return }
        let bytes = measured - indexed
        lock.withLock {
            let previous = restrictedBaselines.updateValue((bytes, indexed, now, inode, partialGeneration), forKey: path)
            guard let previous, previous.inode == inode, previous.generation == partialGeneration,
                  now >= previous.date, now.timeIntervalSince(previous.date) <= 60 else { return }
            let (delta, overflow) = bytes.subtractingReportingOverflow(previous.bytes)
            guard !overflow, delta != 0 else { return }
            var totals = [String: Int64]()
            var item = path
            while true {
                totals[item] = delta
                guard item != root, let parent = PathRules.parentOfNormalizedPath(item) else { break }
                item = parent
            }
            recordLocked(totals, source: .restricted, limited: false, now: now)
        }
    }

    /// Called once per committed batch. A move's two sides share one observation time.
    func record(_ changes: [String: Int64], source: ActivitySource, limited: Bool = false, now: Date = Date()) {
        guard !changes.isEmpty else { return }
        var totals: [String: Int64] = [:]
        for (path, bytes) in changes where bytes != 0 && PathRules.contains(path, under: root) {
            var current = path
            while true {
                totals[current, default: 0] += bytes
                guard current != root, let parent = PathRules.parentOfNormalizedPath(current) else { break }
                current = parent
            }
        }
        // No changed bytes, including an unchanged full calibration, means no observation.
        guard totals.values.contains(where: { $0 != 0 }) else { return }
        lock.withLock { recordLocked(totals, source: source, limited: limited, now: now, leaves: changes) }
    }

    private func recordLocked(_ totals: [String: Int64], source: ActivitySource, limited: Bool, now: Date, leaves: [String: Int64] = [:]) {
        let second = Int(now.timeIntervalSince1970)
        if skipStartupCorrections && (source == .replay || source == .recovery) { return }
        revision &+= 1
        if lastSecond / 3600 != second / 3600 { prune(at: second) }
        if lastSecond != second {
            // Evict only newly expired keys on the common forward path.
            // Restore, clock jumps and out-of-order batches need the full filter.
            if lastSecond >= second - 15 && lastSecond < second {
                for key in (lastSecond - 59)...(second - 60) { seconds.removeValue(forKey: key) }
                if second / 60 != lastSecond / 60 { minutes.removeValue(forKey: second / 60 - 61) }
            } else {
                seconds = seconds.filter { $0.key > second - 60 }
                if lastSecond / 60 != second / 60 { minutes = minutes.filter { $0.key >= second / 60 - 60 } }
            }
            lastSecond = second
        }
        let hour = second / 3600
        // Coalesce both sides of a move before updating the rolling windows.
        for (path, bytes) in totals {
            guard bytes != 0 else { continue }
            let offset = path == root || leaves[path] == nil ? second % 3600 : nil
            hours[hour, default: ActivityBucket()].add(path, bytes: bytes, source: source, chartOffset: offset)
            session.add(path, bytes: bytes, source: source)
            seconds[second, default: ActivityBucket()].add(path, bytes: bytes, source: source)
            minutes[second / 60, default: ActivityBucket()].add(path, bytes: bytes, source: source)
        }
        if limited {
            hours[second / 3600]?.limited = true
            minutes[second / 60]?.limited = true
            seconds[second]?.limited = true
            session.limited = true
        }
        hours[second / 3600]?.compact(root: root, limit: 1024)
        minutes[second / 60]?.compact(root: root, limit: 1024)
        seconds[second]?.compact(root: root, limit: 1024)
        session.compact(root: root, limit: 8192)

    }

    public func trendHistoryStart(now: Date = Date()) -> Date {
        lock.withLock { trendHistoryStart(atHour: Int(now.timeIntervalSince1970) / 3600) }
    }

    private func trendHistoryStart(atHour hour: Int) -> Date {
        max(began, Date(timeIntervalSince1970: Double((hour - retentionDays * 24) * 3600)))
    }

    public func chartHistory(directory: String, now: Date = Date()) -> ActivityTrendHistory {
        let second = Int(now.timeIntervalSince1970)
        let (hours, minutes, seconds, gaps, earliest, started) = lock.withLock {
            (self.hours, self.minutes, self.seconds, self.gaps, trendHistoryStart(atHour: second / 3600), self.started)
        }
        return Self.timeline(directory, hours: hours, minutes: minutes, seconds: seconds, gaps: gaps,
                             earliest: earliest, started: started, now: now)
    }

    private static func timeline(_ directory: String, hours: [Int: ActivityBucket], minutes: [Int: ActivityBucket],
                                 seconds: [Int: ActivityBucket], gaps: [MonitoringGap],
                                 earliest: Date, started: Date, now: Date) -> ActivityTrendHistory {
        let second = Int(now.timeIntervalSince1970)
        let lower = Int(earliest.timeIntervalSince1970)
        let secondStart = max(second - 59, Int(started.timeIntervalSince1970))
        let minuteStart = (second / 60 - 60) * 60
        var points: [ActivityTrendPoint] = []
        var level: Int64 = 0
        func append(_ time: Int, _ delta: Int64) {
            guard delta != 0, time <= second else { return }
            level += delta
            points.append(ActivityTrendPoint(date: max(earliest, Date(timeIntervalSince1970: Double(time))),
                                             deltaBytes: delta, netBytes: level))
        }
        let firstHour = lower / 3600, lastHour = second / 3600
        let keys = firstHour <= lastHour && lastHour - firstHour <= hours.count
            ? Array(firstHour...lastHour)
            : hours.keys.filter { $0 >= firstHour && $0 <= lastHour }.sorted()
        for hour in keys {
            let base = hour * 3600
            guard let bucket = hours[hour], let total = bucket.paths[directory] else { continue }
            if let samples = bucket.detail?.paths[directory], samples.last?.level == total {
                var previous: Int64 = 0
                for sample in samples {
                    if base + sample.offset >= lower { append(base + sample.offset, sample.level - previous) }
                    previous = sample.level
                }
                continue
            }
            // Old archives and paths beyond the detail budget still have exact
            // hourly totals. Split the shared hour and minute only once.
            if base + 3600 <= minuteStart { append(base, total); continue }
            let keys = minutes.keys.filter { $0 / 60 == hour && $0 * 60 >= minuteStart }.sorted()
            if base < minuteStart && lower < minuteStart {
                append(base, total - keys.reduce(0) { $0 + (minutes[$1]?.paths[directory] ?? 0) })
            }
            for key in keys where key * 60 >= lower / 60 * 60 {
                let delta = minutes[key]?.paths[directory] ?? 0
                if key * 60 + 60 <= secondStart { append(key * 60, delta); continue }
                let recent = seconds.keys.filter { $0 / 60 == key && $0 >= secondStart }.sorted()
                if key * 60 < secondStart {
                    append(key * 60, delta - recent.reduce(0) { $0 + (seconds[$1]?.paths[directory] ?? 0) })
                }
                for time in recent { append(time, seconds[time]?.paths[directory] ?? 0) }
            }
        }
        return ActivityTrendHistory(earliest: earliest, through: now,
                                    secondsFrom: max(started, Date(timeIntervalSince1970: Double(second - 60))),
                                    minutesFrom: Date(timeIntervalSince1970: Double(minuteStart)),
                                    points: points, gaps: gaps.map { $0.start..<$0.end })
    }

    public func historicalTrend(directory: String, in range: ClosedRange<Date>, now: Date = Date()) -> ActivityTrend {
        chartHistory(directory: directory, now: now).window(range).trend
    }

    // Keep one aggregate plus its closed prefix. Only the newest bucket
    // normally changes. Compare the exact selected buckets so expiration,
    // compaction, restore and out-of-order writes cannot reuse stale totals.
    private struct WindowCache {
        let versions: [ActivityBucket.Version]
        let prefix: DirectoryActivityWindow
        let full: DirectoryActivityWindow
    }
    private let windowLock = NSLock()
    private var windowCache: WindowCache?

    private struct LiveKey: Equatable {
        let directory: String
        let from: Date
        let minute: Int
        let revision: UInt64
        let interval: TimeInterval?
    }
    private var liveCache: (key: LiveKey, trend: ActivityTrend)?

    package func directoryWindow(directory: String, interval: TimeInterval?, now: Date) -> DirectoryActivityWindow {
        var buckets = [ActivityBucket]()
        _ = readReport(directory: directory, interval: interval, summaryOnly: false, now: now, includeTrend: false) {
            buckets.append($0)
        }
        let versions = buckets.map(\.version)
        let cached = windowLock.withLock { windowCache }
        var prefix = DirectoryActivityWindow(directory: directory)
        if let cached, PathRules.contains(directory, under: cached.full.directory),
           cached.versions.dropLast().elementsEqual(versions.dropLast(), by: { $0 === $1 }) {
            if cached.versions.last === versions.last {
                var result = cached.full
                result.directory = directory
                return result
            }
            prefix = cached.prefix
        } else {
            prefix.merge(buckets.dropLast())
        }
        var full = prefix
        full.merge(buckets.suffix(1))
        if !Task.isCancelled {
            windowLock.withLock {
                windowCache = full.pathCount <= 65_536 ? WindowCache(versions: versions, prefix: prefix, full: full) : nil
            }
        }
        full.directory = directory
        return full
    }

    public func report(directory: String, interval: TimeInterval?, summaryOnly: Bool = false, now: Date = Date(), includeTrend: Bool = true) -> ActivityReport {
        readReport(directory: directory, interval: interval, summaryOnly: summaryOnly, now: now, includeTrend: includeTrend) { _ in }
    }

    private func readReport(directory: String, interval: TimeInterval?, summaryOnly: Bool, now: Date, includeTrend: Bool,
                            includeBucket: (ActivityBucket) -> Void) -> ActivityReport {
        let (seconds, minutes, hours, session, gaps, unavailable, currentIssues, started, began, retentionDays, revision, cached) =
            lock.withLock { (self.seconds, self.minutes, self.hours, self.session, self.gaps, self.unavailable,
                             self.currentIssues, self.started, self.began, self.retentionDays, self.revision, self.liveCache) }
        var result = ActivityReport()
        let second = Int(now.timeIntervalSince1970)
        var recent: Int64 = 0, directoryRecent: Int64 = 0
        for (key, b) in seconds where key > second - 60 && key <= second {
            recent += (b.paths[root] ?? 0) - b.correction(root)
            directoryRecent += (b.paths[directory] ?? 0) - b.correction(directory)
        }
        let observedSeconds = max(1, min(60, now.timeIntervalSince(started)))
        result.rootRate = Double(recent) / observedSeconds
        result.directoryRate = Double(directoryRecent) / observedSeconds
        result.rootSession = session.paths[root] ?? 0
        if summaryOnly { return result }
        result.complete = interval.map { now.timeIntervalSince(started) >= $0 } ?? true
        func include(_ bucket: ActivityBucket) {
            includeBucket(bucket)
            result.net += bucket.paths[directory] ?? 0
            result.correction += bucket.correction(directory)
            for (source, paths) in bucket.sources { result.sources[source, default: 0] += paths[directory] ?? 0 }
            result.limited = result.limited || bucket.limited
            for path in bucket.children(of: directory) {
                result.children[path, default: 0] += bucket.paths[path] ?? 0
            }
        }
        let hour = second / 3600
        let sessionStart = Int(started.timeIntervalSince1970)
        let cutoff = interval.map { second - Int($0) } ?? sessionStart
        let firstHour = cutoff / 3600
        result.from = Date(timeIntervalSince1970: Double(cutoff))
        result.incompleteCoverage = currentIssues.contains { PathRules.contains($0, under: directory) || PathRules.contains(directory, under: $0) }
        if interval != nil {
            result.gap = gaps.contains { $0.end.timeIntervalSince1970 > Double(cutoff) && $0.start <= now }
            if !result.incompleteCoverage {
                result.incompleteCoverage = unavailable.contains { key, paths in key >= firstHour && key <= hour &&
                    paths.contains { PathRules.contains($0, under: directory) || PathRules.contains(directory, under: $0) }
                }
            }
        }
        switch interval {
        case nil:
            include(session)
        case .some(let span) where span <= 60:
            for key in seconds.keys.sorted() where key > cutoff && key <= second {
                let bucket = seconds[key]!
                include(bucket)
            }
        case .some(let span) where span <= 3600:
            result.resolution = 60
            result.from = Date(timeIntervalSince1970: Double(cutoff / 60 * 60))
            for key in minutes.keys.sorted() where key >= cutoff / 60 && key * 60 <= second {
                let bucket = minutes[key]!
                include(bucket)
            }
        default:
            result.resolution = 3600
            result.from = Date(timeIntervalSince1970: Double(firstHour * 3600))
            result.complete = Int(began.timeIntervalSince1970) <= cutoff && (interval ?? 0) <= Double(retentionDays * 86400)
            for key in hours.keys.sorted() where key >= firstHour && key <= hour {
                let bucket = hours[key]!
                include(bucket)
            }
        }
        result.from = max(result.from, interval == nil ? started : began)
        if includeTrend {
            let retained = Date(timeIntervalSince1970: Double((hour - retentionDays * 24) * 3600))
            let from = interval == nil ? max(started, retained) : result.from
            let short = (interval ?? now.timeIntervalSince(started)) <= 60
            let key = LiveKey(directory: directory, from: from, minute: second / 60, revision: revision, interval: interval)
            if !short, let cached, cached.key == key, cached.trend.through <= now {
                result.trend = cached.trend
            } else if short {
                var level: Int64 = 0
                let points = seconds.keys.sorted().compactMap { key -> ActivityTrendPoint? in
                    guard (interval == nil ? key >= sessionStart : key > cutoff), key <= second,
                          let delta = seconds[key]?.paths[directory], delta != 0 else { return nil }
                    level += delta
                    return ActivityTrendPoint(date: Date(timeIntervalSince1970: Double(key)), deltaBytes: delta, netBytes: level)
                }
                if !points.isEmpty {
                    result.trend = ActivityTrend(from: from, through: max(from, Date(timeIntervalSince1970: Double(second))),
                                                 resolution: 1, points: points, gaps: [])
                }
            } else {
                let history = Self.timeline(directory, hours: hours, minutes: minutes, seconds: seconds, gaps: gaps,
                                            earliest: from, started: started, now: now)
                var points = history.points
                if interval == nil, started >= retained, let last = points.last,
                   last.netBytes != result.net {
                    // A coarse bucket crossing a restart may include the old
                    // session. Anchor it to the exact session counter.
                    let excess = last.netBytes - result.net
                    points = points.enumerated().map { index, point in
                        ActivityTrendPoint(date: point.date,
                                           deltaBytes: index == 0 ? point.deltaBytes - excess : point.deltaBytes,
                                           netBytes: point.netBytes - excess)
                    }.filter { $0.deltaBytes != 0 }
                }
                if let last = points.last {
                    let end = max(last.date, from, Date(timeIntervalSince1970: Double(second / 60 * 60)))
                    let resolution = interval == nil ? 60 : result.resolution
                    result.trend = ActivityTrend(from: from, through: end, resolution: resolution,
                                                 points: points, gaps: []).sampled(width: 1440)
                    if let trend = result.trend {
                        lock.withLock { if self.revision == revision { liveCache = (key, trend) } }
                    }
                }
            }
            if let trend = result.trend, !gaps.isEmpty {
                let clipped = gaps.compactMap { gap -> Range<Date>? in
                    let lower = max(from, gap.start), upper = min(trend.through, gap.end)
                    return lower < upper ? lower..<upper : nil
                }
                result.trend = ActivityTrend(from: from, through: trend.through, resolution: trend.resolution,
                                             points: trend.points, gaps: clipped)
            }
        }
        result.complete = result.complete && !result.gap && !result.incompleteCoverage && !result.limited
        result.children = result.children.filter { $0.value != 0 }
        return result
    }
}
