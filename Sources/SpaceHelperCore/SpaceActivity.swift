import Foundation

public enum ActivitySource: String, Codable, Sendable {
    case live, replay, calibration, coverage, recovery, allocationProbe, restricted
}

/// Deltas are inclusive at each path. Parent totals remain usable when fine detail is compacted.
public struct ActivityBucket: Codable, Sendable {
    var paths: [String: Int64] = [:]
    var sources: [String: [String: Int64]] = [:]
    var limited = false

    // The history writer prepares immutable segments on its own queue. A
    // shared version lets the live index adopt them without encoding under
    // the activity lock. A subsequent mutation always detaches first.
    final class Version: @unchecked Sendable, Equatable {
        static func == (lhs: Version, rhs: Version) -> Bool { lhs === rhs }
        private let lock = NSLock()
        private var prepared: ActivitySegment?
        var segment: ActivitySegment? { lock.withLock { prepared } }
        func publish(_ value: ActivitySegment) { lock.withLock { prepared = value } }
    }
    private(set) var version = Version()
    private(set) var cold: ActivitySegment?

    struct Reading {
        var amount: Int64?
        var owner = false
        var folded = false
        var sources: [String: Int64] = [:]
        var children: [(path: String, amount: Int64, directory: Bool)] = []
    }

    func reading(_ path: String) -> Reading {
        if let cold { return cold.reading(path) }
        var result = Reading(amount: paths[path], owner: owners.contains(path), folded: folded.contains(path))
        result.sources = sources.mapValues { $0[path] ?? 0 }
        for child in children(of: path) {
            result.children.append((child, paths[child] ?? 0, owners.contains(child) || !children(of: child).isEmpty))
        }
        return result
    }

    func amount(_ path: String) -> Int64? {
        if let cold { return cold.amount(path) }
        return paths[path]
    }

    func owns(_ path: String) -> Bool {
        if let cold { return cold.reading(path).owner }
        return owners.contains(path)
    }

    // Migrated samples can carry sparse path totals without the inclusive
    // ownership markers produced by the current ledger.
    var hasOpaqueTimelineTotals: Bool {
        guard limited else { return false }
        if let cold {
            let nodes = cold.tree().nodes
            var hasOwner = false
            for node in nodes where node.flags & 2 != 0 {
                hasOwner = true
                guard node.flags & 4 == 0 else { continue }
                let childNet = (node.first..<(node.first + node.count)).reduce(Int64(0)) { $0 &+ nodes[$1].bytes }
                if node.bytes != childNet { return true }
            }
            return !hasOwner
        }
        if owners.isEmpty { return true }
        return owners.contains { owner in
            !folded.contains(owner) && (paths[owner] ?? 0) != children(of: owner).reduce(Int64(0)) {
                $0 &+ (paths[$1] ?? 0)
            }
        }
    }

    func hasFoldedTimelineAncestor(of path: String, root: String) -> Bool {
        let tree = cold?.tree()
        var current = path
        while current != root, let parent = PathRules.parentOfNormalizedPath(current) {
            if let tree {
                if let index = tree.find(parent), tree.nodes[index].flags & 4 != 0 { return true }
            } else if folded.contains(parent) { return true }
            current = parent
        }
        return false
    }

    func directTimelineFolds(at path: String) -> [String] {
        guard limited else { return [] }
        if let cold {
            let tree = cold.tree()
            guard let index = tree.find(path) else { return [] }
            let node = tree.nodes[index]
            return (node.first..<(node.first + node.count)).compactMap { child in
                guard tree.nodes[child].flags & 4 != 0 else { return nil }
                return tree.spellings[child] ?? PathRules.join(path, tree.nodes[child].name)
            }
        }
        return folded.compactMap { PathRules.parentOfNormalizedPath($0) == path ? $0 : nil }
    }

    init(paths: [String: Int64], owners: Set<String>, folded: Set<String>, sources: [String: [String: Int64]]) {
        self.paths = paths
        self.owners = owners
        self.folded = folded
        self.sources = sources
        rebuildChildIndex()
    }

    mutating func adoptSegment() {
        guard cold == nil, let value = version.segment else { return }
        cold = value
        paths = [:]
        owners = []
        folded = []
        sources = [:]
        childrenByParent = [:]
    }

    func expanded() -> ActivityBucket {
        guard let cold else { return self }
        var copy = cold.tree().expand()
        copy.detail = detail
        copy.limited = limited
        copy.version = version
        return copy
    }

    private mutating func prepareMutation() {
        if cold != nil { self = expanded() }
        if !isKnownUniquelyReferenced(&version) || version.segment != nil { version = Version() }
    }

    private var childrenByParent: [String: [String]] = [:]
    // Every directory balance survives file pruning. Once file detail is
    // incomplete, later writes cannot silently recreate just one side.
    private(set) var owners: Set<String> = []
    private(set) var folded: Set<String> = []
    private var compactAfter = 0
    private var compactLimit = 0
    var detail: HourDetail?
    private enum CodingKeys: CodingKey { case paths, sources, limited, detail, owners, folded, segment, rootDelta }

    init() {}
    public init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        if data.contains(.segment) {
            guard let parts = decoder.userInfo[.activityParts] as? HistoryParts else {
                throw HistoryFormatError.invalidManifest
            }
            cold = try parts.load(data.decode(String.self, forKey: .segment))
            limited = try data.decode(Bool.self, forKey: .limited)
            detail = try data.decodeIfPresent(HourDetail.self, forKey: .detail)
            return
        }
        paths = try data.decode([String: Int64].self, forKey: .paths)
        sources = try data.decode([String: [String: Int64]].self, forKey: .sources)
        limited = try data.decode(Bool.self, forKey: .limited)
        detail = try data.decodeIfPresent(HourDetail.self, forKey: .detail)
        owners = try data.decodeIfPresent(Set<String>.self, forKey: .owners) ?? Set(paths.keys)
        folded = try data.decodeIfPresent(Set<String>.self, forKey: .folded) ?? []
        rebuildChildIndex()
        // Convert one legacy bucket at a time. If a valid v1 bucket cannot
        // be packed, keep it live and let saving fail before replacing v1.
        if decoder.userInfo[.activityParts] != nil, let segment = try? ActivitySegment(bucket: self) {
            version.publish(segment)
            adoptSegment()
        }
    }

    public func encode(to encoder: Encoder) throws {
        var data = encoder.container(keyedBy: CodingKeys.self)
        try data.encode(limited, forKey: .limited)
        try data.encodeIfPresent(detail, forKey: .detail)
        if let parts = encoder.userInfo[.activityParts] as? HistoryParts {
            let value: ActivitySegment
            if let cached = cold ?? version.segment { value = cached }
            else {
                value = try ActivitySegment(bucket: self)
                version.publish(value)
            }
            try data.encode(parts.save(value), forKey: .segment)
            // Lightweight read-only capacity checks only need the disk total.
            try data.encode(value.rootDelta, forKey: .rootDelta)
            return
        }
        let raw = expanded()
        try data.encode(raw.paths, forKey: .paths)
        try data.encode(raw.sources, forKey: .sources)
        try data.encode(raw.owners, forKey: .owners)
        if !raw.folded.isEmpty { try data.encode(raw.folded, forKey: .folded) }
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

    static let sharedAllocationKey = "sharedAllocation"

    static func isCorrection(_ key: String) -> Bool {
        key != ActivitySource.restricted.rawValue && key != sharedAllocationKey
    }

    // Continuous restricted samples are live observations with a source label.
    // Replay, reconciliation and sparse-file probes remain outside live rates.
    func correction(_ path: String) -> Int64 {
        if let cold {
            return cold.reading(path).sources.reduce(0) { $0 + (Self.isCorrection($1.key) ? $1.value : 0) }
        }
        return sources.reduce(0) { $0 + (Self.isCorrection($1.key) ? ($1.value[path] ?? 0) : 0) }
    }

    mutating func add(_ path: String, bytes: Int64, source: ActivitySource, chartOffset: Int? = nil) {
        prepareMutation()
        addPrepared(path, bytes: bytes, source: source, chartOffset: chartOffset)
    }

    private mutating func addPrepared(_ path: String, bytes: Int64, source: ActivitySource, chartOffset: Int? = nil) {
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

    mutating func post(_ posting: ActivityPosting, source: ActivitySource, limited: Bool, offset: Int? = nil) {
        prepareMutation()
        if !posting.folded.isEmpty { folded.formUnion(posting.folded) }
        self.limited = self.limited || limited
        for (path, delta) in posting.totals where delta != 0 {
            let directory = posting.directories.contains(path)
            if directory { owners.insert(path) }
            else if !folded.isEmpty, let parent = PathRules.parentOfNormalizedPath(path), folded.contains(parent) { continue }
            addPrepared(path, bytes: delta, source: source, chartOffset: directory ? offset : nil)
        }
        // This is a subset of the path delta, independent of its event source.
        for (path, delta) in posting.possiblyShared where delta != 0 {
            guard paths[path] != nil || posting.directories.contains(path) else { continue }
            sources[Self.sharedAllocationKey, default: [:]][path, default: 0] += delta
        }
    }

    mutating func merge(_ slice: ActivityBucket) {
        prepareMutation()
        if let cold = slice.cold {
            let tree = cold.tree()
            tree.walk(from: "/") { id, path, row in
                if row.flags & 2 != 0 { owners.insert(path) }
                if row.flags & 4 != 0 { folded.insert(path) }
                if row.flags & 1 != 0 { addPrepared(path, bytes: row.bytes, source: .live) }
                for (source, entries) in tree.sources {
                    if let bytes = entries[id] { sources[source, default: [:]][path, default: 0] += bytes }
                }
            }
            limited = limited || slice.limited
            return
        }
        owners.formUnion(slice.owners)
        folded.formUnion(slice.folded)
        for (path, bytes) in slice.paths { addPrepared(path, bytes: bytes, source: .live) }
        for (source, deltas) in slice.sources {
            for (path, bytes) in deltas { sources[source, default: [:]][path, default: 0] += bytes }
        }
        limited = limited || slice.limited
    }

    mutating func compact(root: String, limit: Int) {
        if cold != nil { self = expanded() }
        guard paths.count > limit * 2, compactLimit != limit || paths.count > compactAfter else { return }
        compactLimit = limit
        version = Version()
        // Rank once per entry. Sorting must not derive parents or look up
        // dictionary values on every comparison.
        let direct = Set(children(of: root))
        var ranked = paths.map { path, bytes in
            // A wide root must not crowd a large nested branch out of the
            // history. Rank changes at the smallest preset ahead of tiny peers.
            (path: path, top: path == root || direct.contains(path) || bytes.magnitude >= 100_000_000,
             magnitude: bytes.magnitude)
        }
        ranked.sort {
            if $0.top != $1.top { return $0.top }
            return $0.magnitude == $1.magnitude ? $0.path < $1.path : $0.magnitude > $1.magnitude
        }
        var kept = owners
        kept.insert(root)
        var parents: [String] = []
        for entry in ranked {
            if kept.count >= limit { break }
            parents.removeAll(keepingCapacity: true)
            var item = entry.path
            while !kept.contains(item) {
                parents.append(item)
                guard kept.count + parents.count <= limit, item != root, let parent = PathRules.parentOfNormalizedPath(item) else { break }
                item = parent
            }
            if kept.count + parents.count <= limit { kept.formUnion(parents) }
        }
        var discarded = false
        for path in paths.keys where !kept.contains(path) {
            discarded = true
            if let parent = PathRules.parentOfNormalizedPath(path) { folded.insert(parent) }
        }
        compactAfter = kept.count + limit
        guard discarded else { return }
        paths = paths.filter { kept.contains($0.key) }
        sources = sources.mapValues { values in values.filter { kept.contains($0.key) } }
        rebuildChildIndex()
        limited = true
    }
}

struct MonitoringGap: Codable, Sendable {
    var start: Date
    var end: Date
    // Older readers still see the original interruption. Only a verified
    // replay can join its endpoints for allocation rollback.
    var replayVerifiedAt: Date?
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
    var boundaries: ActivityBoundaries?
    var anchors: [ActivityAnchor]?
    var pendingOverlap: [String: Int64]?
    var writeOrder: UInt64?
    fileprivate var stopped: StoppedActivity?

    package var lastSavedDate: Date { saved }
    public var hour: Int { Int(saved.timeIntervalSince1970) / 3600 }
    public var hasClosedHours: Bool { hours.keys.contains { $0 < hour } }

    // Retain identities, not expanded dictionaries. A backdated posting or a
    // change of scope must replace the base even in the same wall-clock hour.
    struct ClosedState: Equatable {
        let root: String
        let scope: [String]
        let volume: String?
        let began: Date
        let hour: Int
        let versions: [Int: ActivityBucket.Version]
        let sealed: Set<Int>
    }
    var closedState: ClosedState {
        ClosedState(root: root, scope: scope, volume: fileSystemVolumeUUID, began: began, hour: hour,
                    versions: hours.filter { $0.key < hour }.mapValues(\.version),
                    sealed: Set(boundaries?.closed.keys.map { $0 } ?? []))
    }

    // The app only appends live observations to the current hour. A retention
    // change, clear, import or new session invalidates this optimization.
    public func recentOnly() -> Self {
        var recent = self
        recent.boundaries = nil
        recent.hours = hours.filter { $0.key >= hour }
        return recent
    }

    public func addingClosedHours(from base: Self) -> Self? {
        guard base.root == root, base.scope == scope, base.fileSystemVolumeUUID == fileSystemVolumeUUID,
              base.began == began, base.saved <= saved, base.hour == hour else { return nil }
        var merged = self
        merged.boundaries = base.boundaries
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

    private func insertionIndex(_ date: Date, afterEqual: Bool) -> Int {
        var low = 0
        var high = points.count
        while low < high {
            let middle = (low + high) / 2
            if points[middle].date < date || (afterEqual && points[middle].date == date) { low = middle + 1 }
            else { high = middle }
        }
        return low
    }

    public func window(_ range: ClosedRange<Date>) -> (trend: ActivityTrend, scale: ClosedRange<Double>) {
        let start = range.lowerBound
        let end = range.upperBound
        let first = insertionIndex(start, afterEqual: false)
        let last = insertionIndex(end, afterEqual: true)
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
    /// Path delta on files with possible block sharing. This is not a
    /// measurement of unique, shared, or physically released blocks.
    public var possiblySharedAllocationDelta: Int64 { sources[ActivityBucket.sharedAllocationKey] ?? 0 }
    package static var sharedAllocationKey: String { ActivityBucket.sharedAllocationKey }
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
    private let coverageRoot: String
    package var net: Int64 { totals[directory] ?? 0 }
    fileprivate var pathCount: Int { totals.count }
    fileprivate var identity = UUID()
    private var totals: [String: Int64] = [:]
    private var children: [String: [String]] = [:]
    private var folded = Set<String>()

    fileprivate init(directory: String) {
        self.directory = directory
        coverageRoot = directory
    }

    fileprivate mutating func merge(_ buckets: ArraySlice<ActivityBucket>) {
        guard !buckets.isEmpty else { return }
        identity = UUID()
        for bucket in buckets {
            if let cold = bucket.cold {
                cold.tree().walk(from: directory, cancellable: true) { _, path, row in
                    if row.flags & 4 != 0 { folded.insert(path) }
                    guard row.flags & 8 != 0 else { return }
                    if path != directory, totals[path] == nil, let parent = PathRules.parentOfNormalizedPath(path) {
                        children[parent, default: []].append(path)
                    }
                    totals[path, default: 0] += row.bytes
                }
                continue
            }
            folded.formUnion(bucket.folded)
            totals[directory, default: 0] += bucket.amount(directory) ?? 0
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
        // Scope root: surviving direct changes. Else: current totals outside listed subtrees.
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
        resolvedRows(in: store, minimum: minimum, smart: smart, maxDepth: maxDepth).entries
    }

    /// Resolve inclusive sizes after restricted measurements and before sign
    /// filtering. A listed subtree belongs only to its nearest listed parent.
    package func resolvedRows(in store: IndexStore, minimum: UInt64, smart: Bool = true,
                              maxDepth: Int? = nil, adjust: ([SearchResult]) -> [SearchResult] = { $0 })
        -> (entries: [String: Entry], rows: [SearchResult]) {
        var entries = locatePaths(in: store, minimum: minimum, smart: smart, maxDepth: maxDepth)
        guard !entries.isEmpty else { return ([:], []) }
        var rows = adjust(store.activityDirectoryRows(entries.keys))
        let parents = Set(entries.compactMap { $0.value.remainder && $0.key != directory ? $0.key : nil })
        var excluded = [String: DirectoryTotals]()
        var missing = Set<String>()
        if !parents.isEmpty {
            let inclusive = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
            for key in entries.keys where key != directory {
                if Task.isCancelled { return ([:], []) }
                var cursor = PathRules.parentOfNormalizedPath(key)
                while let path = cursor, path != directory {
                    if parents.contains(path) {
                        if let size = inclusive[key]?.totals {
                            excluded[path, default: .zero] = excluded[path, default: .zero] + size
                        } else {
                            missing.insert(path)
                        }
                        break
                    }
                    cursor = PathRules.parentOfNormalizedPath(path)
                }
            }
        }
        for i in rows.indices {
            let row = rows[i]
            guard var entry = entries[row.id], entry.remainder else { continue }
            if row.id != directory, let whole = row.totals, let children = excluded[row.id],
               !missing.contains(row.id) {
                let rest = whole - children
                if rest.allocatedSize >= 0, rest.logicalSize >= 0, rest.fileCount >= 0 {
                    entry.remainingTotals = rest
                }
            }
            entries[row.id] = entry
            rows[i] = SearchResult(metadata: row.metadata, totals: entry.remainingTotals)
        }
        return (entries, rows)
    }

    private func locatePaths(in store: IndexStore, minimum: UInt64, smart: Bool,
                             maxDepth: Int?) -> [String: Entry] {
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
            var childNet: Int64 = 0
            var smallPeers = 0
            var mixed = false
        }
        var output = [String: Entry]()
        var branches = [String: Branch]()
        guard let root = store.activityRoot(at: directory) else { return [:] }
        // The deepest qualifying directory must qualify on its own net.
        // Mark its ancestors even if they net to zero. Outside those chains
        // no descendant can claim a row. Only the scope root needs file sizes.
        var ancestors = Set<String>()
        if minimum > 0 {
            func markAncestors(of path: String) {
                var parent = PathRules.parentOfNormalizedPath(path)
                while let key = parent, key != directory, ancestors.insert(key).inserted {
                    parent = PathRules.parentOfNormalizedPath(key)
                }
            }
            if directory == coverageRoot {
                for (path, delta) in totals where path != directory && qualifies(delta) {
                    if Task.isCancelled { return [:] }
                    markAncestors(of: path)
                }
            } else {
                // A cached parent window may contain many unrelated branches.
                // A drill-down only needs the paths in the selected subtree.
                var pending = children[directory] ?? []
                while let path = pending.popLast() {
                    if Task.isCancelled { return [:] }
                    if qualifies(totals[path] ?? 0) { markAncestors(of: path) }
                    if let descendants = children[path] { pending.append(contentsOf: descendants) }
                }
            }
        }
        let limit = maxDepth ?? Int.max
        var directFiles = [IndexStore.ActivityNode]()
        var stack = [(directory, root, 0, false)]
        while let (path, node, depth, visited) = stack.popLast() {
            if Task.isCancelled { return [:] }
            let delta = totals[path] ?? 0
            if !visited {
                stack.append((path, node, depth, true))
                guard depth < limit, !store.accessDenied(at: path) else { continue }
                if depth > 0, minimum > 0, !ancestors.contains(path) { continue }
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
                        if depth == 0 { directFiles.append(next) }
                    }
                }
                continue
            }
            var branch = branches.removeValue(forKey: path) ?? Branch()
            let remaining = delta - branch.listed
            // At the scope root only attribute identifiable direct files.
            // Missing paths and unrelated small branches stay in the unlisted balance.
            if depth == 0 {
                if !folded.contains(path), qualifies(branch.files) {
                    output[path] = Entry(delta: branch.files, remainder: true, remainingTotals: store.activityFileTotals(directFiles[...]))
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
                output[path] = Entry(delta: remaining, remainder: branch.count > 0)
                branch.listed = delta
                branch.count += 1
                branch.single = path
            }
            guard let parent = PathRules.parentOfNormalizedPath(path) else { continue }
            var up = branches[parent] ?? Branch()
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
    private var boundaries = ActivityBoundaries()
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
    private var anchors: [ActivityAnchor] = []
    private var durableCheckpoint: UUID?
    private var durableBase: UUID?
    private var startupOverlap: [String: Int64] = [:]
    private var uncertainRecoveryStart: Date?
    private var pendingRestartGap: MonitoringGap?

    func markIndexFreeze(savedAt: Date? = nil, fallbackDate: Date? = nil, eventID: UInt64, records: Int,
                         allocated: Int64, checkpointID: UUID? = nil, alternate: (Date, UUID)? = nil) {
        lock.withLock {
            guard records > 0 else { return }
            let anchor = ActivityAnchor(savedAt: savedAt, fallbackDate: fallbackDate, eventID: eventID, records: records,
                                        allocated: allocated, direct: startupOverlap, checkpointID: checkpointID)
            if checkpointID != nil {
                anchors = anchors.filter { $0.checkpointID != nil &&
                    ($0.checkpointID == durableCheckpoint || $0.checkpointID == durableBase) }
            } else {
                anchors = Array(anchors.suffix(1))
            }
            anchors.append(anchor)
            if let (date, id) = alternate {
                var alternative = anchor
                alternative.savedAt = date
                alternative.fallbackDate = nil
                alternative.checkpointID = id
                anchors.append(alternative)
            }
            revision &+= 1
        }
    }

    func commitIndexFreeze(_ checkpointID: UUID?, base: Bool) {
        guard let checkpointID else { return }
        lock.withLock {
            durableCheckpoint = checkpointID
            if base { durableBase = checkpointID }
        }
    }

    // On a resumed index the old base may still be needed if its delta is
    // later rejected. Keep both usable anchors across subsequent freezes.
    func attachIndexCheckpoint(savedAt: Date?, checkpointID: UUID?, baseID: UUID?,
                               eventID: UInt64, records: Int, allocated: Int64) {
        lock.withLock {
            durableCheckpoint = checkpointID
            durableBase = baseID
            guard records > 0 else { return }
            let anchor = ActivityAnchor(savedAt: savedAt, eventID: eventID, records: records,
                                        allocated: allocated, direct: startupOverlap, checkpointID: checkpointID)
            anchors.removeAll { checkpointID != nil && $0.checkpointID == checkpointID }
            anchors.append(anchor)
        }
    }

    package func markHistoryUnavailable(since: Date?) {
        lock.withLock {
            let start = since ?? started.addingTimeInterval(-Double(retentionDays * 86400))
            uncertainRecoveryStart = min(start, uncertainRecoveryStart ?? start)
            pendingRestartGap = nil
            revision &+= 1
        }
    }

    private func visibleGaps(through now: Date) -> [MonitoringGap] {
        guard let uncertainRecoveryStart, uncertainRecoveryStart < now else { return gaps }
        let ranges = (gaps + [MonitoringGap(start: uncertainRecoveryStart, end: now)]).sorted { $0.start < $1.start }
        var merged = [MonitoringGap]()
        for range in ranges {
            if let last = merged.last, range.start <= last.end {
                merged[merged.count - 1] = MonitoringGap(start: last.start, end: max(last.end, range.end))
            } else { merged.append(range) }
        }
        return merged
    }

    private var hasShortHistory = true
    private var revision: UInt64 = 0
    private var archiveSequence: UInt64 = 0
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
        for key in hours.keys where key < second / 3600 { hours[key]?.adoptSegment() }
        for key in minutes.keys where key < second / 60 { minutes[key]?.adoptSegment() }
        boundaries.seal(before: second / 3600, minutes: minutes, hours: hours, root: root)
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
            archiveSequence &+= 1
            return ActivityArchive(root: root, scope: scope, fileSystemVolumeUUID: fileSystemVolumeUUID, began: began, saved: now,
                                   hours: hours, minutes: minutes, gaps: visibleGaps(through: now), unavailable: unavailable,
                                   eventID: eventID, records: records, allocated: allocated,
                                   boundaries: boundaries, anchors: anchors.isEmpty ? nil : anchors,
                                   pendingOverlap: startupOverlap.isEmpty ? nil : startupOverlap,
                                   writeOrder: archiveSequence, stopped: stopped ? StoppedActivity(started: started, seconds: seconds,
                                                                      session: session, startMinute: archivedStartMinute) : nil)
        }
    }

    public enum Restoration: String, Sendable {
        case incompatible, exact, anchored, indexAhead, unverified
    }

    @discardableResult
    public func restore(_ archive: ActivityArchive, scope: [String], fileSystemVolumeUUID: String? = nil,
                        eventID: UInt64, records: Int, allocated: Int64, stopped: Bool = false, indexSavedAt: Date? = nil,
                        checkpointID: UUID? = nil) -> Restoration {
        lock.withLock {
            hasShortHistory = !stopped
            guard archive.root == root, archive.began <= archive.saved else { return .incompatible }
            let sameJournalScope = archive.scope == scope
            if let savedVolumeUUID = archive.fileSystemVolumeUUID, let fileSystemVolumeUUID {
                // The first scope entry identifies the FSEvents journal. The rest are exclusions.
                guard savedVolumeUUID == fileSystemVolumeUUID,
                      archive.scope.dropFirst() == scope.dropFirst() else { return .incompatible }
            } else {
                guard sameJournalScope else { return .incompatible }
            }
            liveCache = nil
            lastSecond = Int.min
            began = archive.began
            boundaries = archive.boundaries ?? ActivityBoundaries()
            boundaries.resume(at: archive.hour)
            hours = archive.hours
            minutes = archive.minutes
            archivedStartMinute = minutes[Int(started.timeIntervalSince1970) / 60]
            gaps = archive.gaps
            pendingRestartGap = nil
            unavailable = archive.unavailable
            if archive.saved < started {
                gaps.append(MonitoringGap(start: archive.saved, end: started))
                if gaps.count > 1024 {
                    let combined = MonitoringGap(start: gaps[0].start, end: gaps[1].end)
                    gaps.replaceSubrange(0..<2, with: [combined])
                }
            }
            anchors = (archive.anchors ?? []).filter { $0.checkpointID != nil }
            startupOverlap.removeAll()
            uncertainRecoveryStart = nil
            let anchor = records > 0 ? archive.anchors?.last {
                (sameJournalScope || ($0.checkpointID != nil && $0.checkpointID == checkpointID)) &&
                    $0.matches(savedAt: indexSavedAt, checkpointID: checkpointID,
                           eventID: eventID, records: records, allocated: allocated, archive: archive)
            } : nil
            let exact = sameJournalScope && archive.eventID == eventID &&
                archive.records == records && archive.allocated == allocated &&
                (checkpointID == nil || anchors.isEmpty || anchor != nil)
            // A different journal cannot share a cursor. When the history is
            // ahead, subtract only changes proven to be in both histories.
            // With a newer index, replay starts after the archived cursor.
            skipStartupCorrections = anchor == nil && (!sameJournalScope || (!exact && eventID <= archive.eventID))
            // Identical counts, cursor and net bytes can still conceal a
            // balanced move. A time-matched freeze distinguishes that case.
            if skipStartupCorrections {
                uncertainRecoveryStart = min(archive.saved, indexSavedAt ?? archive.saved)
            }
            if let anchor, !exact || indexSavedAt != nil || checkpointID != nil {
                startupOverlap = anchor.direct
            } else if exact, let pending = archive.pendingOverlap,
                      pending.allSatisfy({ PathRules.contains($0.key, under: root) && $0.value != Int64.min }) {
                startupOverlap = pending
            }
            prune(at: Int(started.timeIntervalSince1970))
            // A normal launch starts a new live session. Only a matching, frozen
            // index may rehydrate the previous session and its second buckets.
            if stopped, exact, startupOverlap.isEmpty, let frozen = archive.stopped,
               archive.saved == started, frozen.started <= archive.saved {
                started = frozen.started
                seconds = frozen.seconds
                session = frozen.session
                archivedStartMinute = frozen.startMinute
                hasShortHistory = true
            }
            if skipStartupCorrections { return .unverified }
            if !stopped, records > 0, sameJournalScope, exact || anchor != nil,
               archive.saved < started {
                pendingRestartGap = MonitoringGap(start: archive.saved, end: started)
            }
            if anchor != nil { return .anchored }
            return exact ? .exact : .indexAhead
        }
    }

    // No path data leaves the activity lock. An empty, observed minute is
    // distinct from the first partial minute of a restarted monitor.
    package func rootMinute(_ key: Int) -> ActivityReport? {
        lock.withLock {
            let start = Date(timeIntervalSince1970: Double(key * 60))
            guard root == "/", start >= started, start >= began, key >= lastSecond / 60 - 60,
                  !visibleGaps(through: start + 60).contains(where: { $0.end > start && $0.start < start + 60 }) else { return nil }
            var result = ActivityReport()
            result.incompleteCoverage = !currentIssues.isEmpty || unavailable[key / 60]?.isEmpty == false
            if let bucket = minutes[key] {
                result.net = bucket.amount(root) ?? 0
                result.limited = bucket.limited
                result.sources = bucket.reading(root).sources
            }
            return result
        }
    }

    func caughtUp(now: Date = Date()) {
        lock.withLock {
            skipStartupCorrections = false
            if uncertainRecoveryStart != nil {
                gaps = visibleGaps(through: now)
                uncertainRecoveryStart = nil
                revision &+= 1
            }
            // A path can return to its checkpoint size while offline. In that
            // case replay produces no mutation for it; settle its prior delta.
            guard !startupOverlap.isEmpty else { return }
            let remaining = startupOverlap.mapValues { -$0 }
            startupOverlap.removeAll()
            commitLocked(remaining, source: .recovery, limited: true, now: now, owners: Set(remaining.keys))
        }
    }

    @discardableResult
    func verifyRestartReplay(now: Date = Date()) -> Bool {
        lock.withLock {
            guard let pendingRestartGap, uncertainRecoveryStart == nil, !skipStartupCorrections,
                  startupOverlap.isEmpty, now >= pendingRestartGap.end,
                  let index = gaps.lastIndex(where: {
                      $0.start == pendingRestartGap.start && $0.end == pendingRestartGap.end
                  }) else { return false }
            gaps[index].replayVerifiedAt = now
            self.pendingRestartGap = nil
            revision &+= 1
            return true
        }
    }

    public func clear(now: Date = Date()) {
        lock.withLock {
            restrictedBaselines.removeAll()
            startupOverlap.removeAll()
            anchors.removeAll()
            uncertainRecoveryStart = nil
            pendingRestartGap = nil
            lastSecond = Int.min
            skipStartupCorrections = false
            revision &+= 1
            began = now
            started = now
            session = ActivityBucket()
            archivedStartMinute = nil
            boundaries = ActivityBoundaries()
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
            boundaries.invalidate(hour: hour)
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
            let posting = ActivityPosting([path: delta], root: root, owners: [path])
            recordLocked(posting, source: .restricted, limited: false, now: now)
        }
    }

    /// One observation time and one set of inclusive amounts for every view.
    func record(_ changes: [String: Int64], source: ActivitySource, limited: Bool = false,
                now: Date = Date(), owners: Set<String> = [], possiblyShared: [String: Int64] = [:]) {
        guard !changes.isEmpty else { return }
        lock.withLock {
            if skipStartupCorrections && (source == .replay || source == .recovery) { return }
            guard !startupOverlap.isEmpty, source != .restricted else {
                commitLocked(changes, source: source, limited: limited, now: now, owners: owners, possiblyShared: possiblyShared)
                return
            }
            var adjusted = changes
            var folded = owners
            var comparableSharing = possiblyShared
            for (path, bytes) in changes where bytes != 0 {
                let owner = path == root || owners.contains(path) ? path : PathRules.parentOfNormalizedPath(path) ?? root
                if let overlap = startupOverlap.removeValue(forKey: owner) {
                    adjusted[owner, default: 0] -= overlap
                    if !comparableSharing.isEmpty {
                        comparableSharing = comparableSharing.filter {
                            $0.key != owner && PathRules.parentOfNormalizedPath($0.key) != owner
                        }
                    }
                    folded.insert(owner)
                }
            }
            commitLocked(adjusted, source: source, limited: limited || !folded.isEmpty, now: now,
                         owners: folded, possiblyShared: comparableSharing)
        }
    }

    private func commitLocked(_ changes: [String: Int64], source: ActivitySource, limited: Bool,
                              now: Date, owners: Set<String>, possiblyShared: [String: Int64] = [:]) {
        let posting = ActivityPosting(changes, root: root, owners: owners, possiblyShared: possiblyShared)
        guard posting.totals.values.contains(where: { $0 != 0 }) else { return }
        if source != .restricted {
            for i in anchors.indices { anchors[i].add(changes, owners: owners, root: root) }
        }
        recordLocked(posting, source: source, limited: limited, now: now)
    }

    private func recordLocked(_ posting: ActivityPosting, source: ActivitySource, limited: Bool, now: Date) {
        let second = Int(now.timeIntervalSince1970)
        revision &+= 1
        if second < lastSecond {
            let hour = second / 3600, minute = second / 60
            let latestHour = lastSecond / 3600
            if hour >= latestHour - retentionDays * 24 {
                hours[hour, default: ActivityBucket()].post(posting, source: source, limited: limited)
                hours[hour]?.detail = nil
                hours[hour]?.compact(root: root, limit: 1024)
            }
            if second >= Int(started.timeIntervalSince1970) {
                session.post(posting, source: source, limited: limited)
                session.compact(root: root, limit: 8192)
            }
            if second > lastSecond - 60 {
                seconds[second, default: ActivityBucket()].post(posting, source: source, limited: limited)
                seconds[second]?.compact(root: root, limit: 1024)
            }
            if minute >= lastSecond / 60 - 60 {
                minutes[minute, default: ActivityBucket()].post(posting, source: source, limited: limited)
                minutes[minute]?.compact(root: root, limit: 1024)
            }
            boundaries.postLate(posting, minute: minute, currentHour: latestHour, source: source,
                                limited: limited, root: root, minuteBucket: minutes[minute])
            return
        }
        if lastSecond / 60 != second / 60, let previous = minutes[lastSecond / 60] {
            boundaries.finishMinute(lastSecond / 60, bucket: previous, root: root)
        }
        if lastSecond / 3600 != second / 3600 {
            prune(at: second)
        }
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
        hours[hour, default: ActivityBucket()].post(posting, source: source, limited: limited, offset: second % 3600)
        session.post(posting, source: source, limited: limited)
        seconds[second, default: ActivityBucket()].post(posting, source: source, limited: limited)
        minutes[second / 60, default: ActivityBucket()].post(posting, source: source, limited: limited)
        hours[second / 3600]?.compact(root: root, limit: 1024)
        minutes[second / 60]?.compact(root: root, limit: 1024)
        if boundaries.closed[hour] != nil {
            boundaries.postLate(posting, minute: second / 60, currentHour: hour, source: source,
                                limited: limited, root: root, minuteBucket: minutes[second / 60])
        }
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
        let (hours, minutes, seconds, gaps, earliest, started, closed) = lock.withLock {
            (self.hours, self.minutes, self.seconds, self.visibleGaps(through: now), trendHistoryStart(atHour: second / 3600), self.started, boundaries.closed)
        }
        return Self.timeline(directory, hours: hours, minutes: minutes, seconds: seconds, gaps: gaps,
                             earliest: earliest, started: started, now: now, closed: closed)
    }

    private static func timeline(_ directory: String, hours: [Int: ActivityBucket], minutes: [Int: ActivityBucket],
                                 seconds: [Int: ActivityBucket], gaps: [MonitoringGap],
                                 earliest: Date, started: Date, now: Date,
                                 closed: [Int: [Int: ActivityBucket]] = [:]) -> ActivityTrendHistory {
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
            guard let bucket = hours[hour], let total = bucket.amount(directory) else { continue }
            // Downsampling can remove the last point before a rolling
            // boundary. Restore only missing minute-end levels, keeping
            // the original extrema and their timestamps.
            if let slices = closed[hour], bucket.owns(directory) {
                let samples = bucket.detail?.paths[directory] ?? []
                var index = 0
                var previous: Int64 = 0, expected: Int64 = 0
                for offset in 0..<60 {
                    let end = (offset + 1) * 60
                    while index < samples.count && samples[index].offset < end {
                        let sample = samples[index]
                        append(base + sample.offset, sample.level - previous)
                        previous = sample.level
                        index += 1
                    }
                    expected += slices[hour * 60 + offset]?.amount(directory) ?? 0
                    append(base + end - 1, expected - previous)
                    previous = expected
                }
                continue
            }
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
                append(base, total - keys.reduce(0) { $0 + (minutes[$1]?.amount(directory) ?? 0) })
            }
            for key in keys where key * 60 >= lower / 60 * 60 {
                let delta = minutes[key]?.amount(directory) ?? 0
                if key * 60 + 60 <= secondStart { append(key * 60, delta); continue }
                let recent = seconds.keys.filter { $0 / 60 == key && $0 >= secondStart }.sorted()
                if key * 60 < secondStart {
                    append(key * 60, delta - recent.reduce(0) { $0 + (seconds[$1]?.amount(directory) ?? 0) })
                }
                for time in recent { append(time, seconds[time]?.amount(directory) ?? 0) }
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

    package func timelineRead(now: Date) -> TimelineRead {
        let last = Int(now.timeIntervalSince1970)
        return lock.withLock {
            TimelineRead(root: root, now: now, hours: hours, minutes: minutes, seconds: seconds,
                         edges: boundaries.closed, invalidated: boundaries.invalidatedHours,
                         gaps: visibleGaps(through: now), unavailable: unavailable,
                         issues: currentIssues, issuesSince: issuesSince, earliest: trendHistoryStart(atHour: last / 3600),
                         secondStart: hasShortHistory ? max(last - 59, Int(started.timeIntervalSince1970.rounded(.up))) : last + 1)
        }
    }

    package func timelineHistory(from: Date, through: Date?, now: Date) -> TimelineHistory {
        timelineRead(now: now).history(from: from, through: through)
    }

    package struct TimelineRead: Sendable {
        let root: String
        let now: Date
        let hours: [Int: ActivityBucket]
        let minutes: [Int: ActivityBucket]
        let seconds: [Int: ActivityBucket]
        let edges: [Int: [Int: ActivityBucket]]
        let invalidated: Set<Int>
        let gaps: [MonitoringGap]
        let unavailable: [Int: Set<String>]
        let issues: Set<String>
        let issuesSince: Int?
        let earliest: Date
        let secondStart: Int

        package func history(from: Date, through: Date?) -> TimelineHistory {
            let last = Int(now.timeIntervalSince1970)
            let lastHour = last / 3600
            let empty = TimelineHistory(from: nil, through: nil, buckets: [], gap: false, unavailable: [], root: root)
            let recentMinute = last / 60 - 60
            // Older archives do not record how far pruning previously went.
            // A longer retention setting cannot bring back discarded hours.
            let oldestSaved = min((hours.keys.min() ?? lastHour) * 3600, recentMinute * 60)
            let availableFrom = max(earliest, Date(timeIntervalSince1970: Double(oldestSaved)))
            let first = Int(availableFrom.timeIntervalSince1970.rounded(.up))
            let isPoint = through == nil
            guard from <= now, (through ?? from) >= availableFrom else { return empty }

            var lower = Int(max(from, availableFrom).timeIntervalSince1970.rounded(isPoint ? .down : .up))
            var pointResolution: Int?
            func hasCoarseOnlyTotals(_ hour: Int) -> Bool {
                invalidated.contains(hour) || hours[hour]?.hasOpaqueTimelineTotals == true
            }
            // A point is the state immediately before observations in its bucket.
            // The rollback must include the current partial bucket up to the index read.
            let upper = through.map { Int(min($0, now).timeIntervalSince1970.rounded(.down)) } ?? (last + 1)
            if isPoint && (lower < secondStart || hasCoarseOnlyTotals(lower / 3600)) {
                let hour = lower / 3600
                let resolution = !hasCoarseOnlyTotals(hour) && (lower / 60 >= recentMinute || edges[hour] != nil) ? 60 : 3600
                lower = lower / resolution * resolution
                pointResolution = resolution
            } else if isPoint {
                pointResolution = 1
            }
            guard lower < upper, lower >= first else { return empty }

            var buckets = [ActivityBucket]()
            var opaqueBuckets = Set<ObjectIdentifier>()
            var bridgedReplayBuckets = Set<ObjectIdentifier>()
            let selectedStart = Date(timeIntervalSince1970: Double(lower))
            let replayWindows = isPoint ? gaps.compactMap { gap -> Range<TimeInterval>? in
                guard let verified = gap.replayVerifiedAt, gap.end < verified,
                      selectedStart <= gap.start, from <= gap.start else { return nil }
                return gap.end.timeIntervalSince1970..<verified.timeIntervalSince1970
            } : []
            var missingSlice = false
            var coveredFrom: Int?
            var coveredThrough: Int?
            func add(_ start: Int, _ end: Int, _ bucket: ActivityBucket?) {
                coveredFrom = coveredFrom ?? start
                coveredThrough = end
                if let bucket {
                    buckets.append(bucket)
                    // Do not bless .replay from a coarse bucket that can also
                    // contain observations outside the verified startup.
                    if replayWindows.contains(where: { Double(start) >= $0.lowerBound && Double(end) <= $0.upperBound }) {
                        bridgedReplayBuckets.insert(ObjectIdentifier(bucket.version))
                    }
                }
            }
            for hour in (lower / 3600)...((upper - 1) / 3600) {
                if Task.isCancelled { return empty }
                let start = hour * 3600, end = start + 3600
                let containsVerifiedReplay = replayWindows.contains { Double(start) < $0.upperBound && Double(end) > $0.lowerBound }
                let canSplitHour = !hasCoarseOnlyTotals(hour) && (edges[hour] != nil || start / 60 >= recentMinute)
                if start >= lower && (end <= upper || isPoint) && !(containsVerifiedReplay && canSplitHour) {
                    if let whole = hours[hour], whole.limited, invalidated.contains(hour) || whole.hasOpaqueTimelineTotals {
                        opaqueBuckets.insert(ObjectIdentifier(whole.version))
                    }
                    add(start, min(end, upper), hours[hour])
                    continue
                }
                // Only edge hours need minute or second detail. A known empty
                // bucket covers time; a missing finer representation does not.
                if hasCoarseOnlyTotals(hour) {
                    missingSlice = true
                    continue
                }
                let edge = edges[hour]
                let sliceStart = max(start, lower), sliceEnd = min(end, upper)
                for minute in (sliceStart / 60)...((sliceEnd - 1) / 60) {
                    let begin = minute * 60, finish = begin + 60
                    let live = minute >= recentMinute
                    let replayEdge = begin >= secondStart && replayWindows.contains {
                        Double(begin) < $0.upperBound && Double(finish) > $0.lowerBound
                            && (Double(begin) < $0.lowerBound || Double(finish) > $0.upperBound)
                    }
                    if begin >= sliceStart && (finish <= sliceEnd || isPoint) && (live || edge != nil) && !replayEdge {
                        let bucket = live ? minutes[minute] : edge?[minute]
                        add(begin, min(finish, sliceEnd), bucket)
                    } else {
                        let secondsFrom = max(begin, sliceStart, secondStart)
                        let secondsThrough = min(finish, sliceEnd)
                        if secondsFrom < secondsThrough {
                            for second in secondsFrom..<secondsThrough {
                                add(second, second + 1, seconds[second])
                            }
                        }
                    }
                }
            }

            guard let start = coveredFrom, let end = coveredThrough else {
                return TimelineHistory(from: nil, through: nil, buckets: [], gap: missingSlice,
                                       unavailable: [], root: root)
            }
            let startDate = Date(timeIntervalSince1970: Double(start))
            let endDate = isPoint ? now : Date(timeIntervalSince1970: Double(end))
            let interrupted = gaps.contains { $0.start < endDate && $0.end > startDate }
            let rollbackInterrupted = isPoint && gaps.contains { gap in
                guard let verified = gap.replayVerifiedAt, verified >= gap.end else {
                    return gap.start < endDate && gap.end > startDate
                }
                // A raw click inside the restart can round to a bucket before
                // the checkpoint. It still cannot identify a point in the gap.
                return (gap.start < from && from < verified) || (gap.start < startDate && startDate < verified)
            }
            let finalHour = (end - 1) / 3600
            let activeIssues = issuesSince.map { $0 <= finalHour } == true ? issues : []
            var coverage = activeIssues
            var coverageSummarized = false
            for (hour, paths) in unavailable where hour >= start / 3600 && hour <= finalHour {
                // The persisted root marker also represents hours with too
                // many issue paths to retain. Only current issues can identify
                // an actual root-wide denial here.
                if paths.contains(root) { coverageSummarized = true }
                coverage.formUnion(paths.lazy.filter { $0 != root })
            }
            return TimelineHistory(from: start, through: isPoint ? last : end, buckets: buckets,
                                   gap: interrupted || missingSlice, unavailable: coverage, root: root,
                                   pointResolution: pointResolution, opaqueBuckets: opaqueBuckets,
                                   coverageSummarized: coverageSummarized,
                                   rollbackInterrupted: isPoint ? rollbackInterrupted || missingSlice : nil,
                                   bridgedReplayBuckets: bridgedReplayBuckets)
        }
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
        let buckets = directoryBuckets(interval: interval, now: now)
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

    // Work on a snapshot outside the activity lock:
    // different readers can request different intervals at the same time.
    private static func reportHours(_ hours: [Int: ActivityBucket], boundaries: ActivityBoundaries, interval: TimeInterval?, now: Date) -> ([Int: ActivityBucket], Bool) {
        guard let span = interval, span > 3600, span <= 86400 else { return (hours, false) }
        let minute = (Int(now.timeIntervalSince1970) - Int(span)) / 60
        guard minute % 60 != 0, let whole = hours[minute / 60] else { return (hours, true) }
        guard let edge = boundaries.suffix(from: minute, whole: whole) else { return (hours, false) }
        var selected = hours
        selected[minute / 60] = edge
        return (selected, true)
    }

    // Both change views need the exact report window, without materializing
    // the immediate-child summary, trend, rates or coverage for each query.
    func directoryBuckets(interval: TimeInterval?, now: Date) -> [ActivityBucket] {
        let second = Int(now.timeIntervalSince1970)
        switch interval {
        case nil:
            return [lock.withLock { session }]
        case .some(let span) where span <= 60:
            let values = lock.withLock { seconds }
            return Self.buckets(values, from: second - Int(span) + 1, through: second)
        case .some(let span) where span <= 3600:
            let values = lock.withLock { minutes }
            return Self.buckets(values, from: (second - Int(span)) / 60, through: second / 60)
        case .some(let span):
            let (values, edges) = lock.withLock { (hours, boundaries) }
            let (aligned, _) = Self.reportHours(values, boundaries: edges, interval: span, now: now)
            return Self.buckets(aligned, from: (second - Int(span)) / 3_600, through: second / 3_600)
        }
    }

    private static func buckets(_ source: [Int: ActivityBucket], from first: Int, through last: Int) -> [ActivityBucket] {
        source.keys.filter { $0 >= first && $0 <= last }.sorted().compactMap { source[$0] }
    }

    func readReport(directory: String, interval: TimeInterval?, summaryOnly: Bool, now: Date, includeTrend: Bool,
                            includeBucket: (ActivityBucket) -> Void) -> ActivityReport {
        let (seconds, minutes, archivedHours, edges, session, gaps, unavailable, currentIssues,
             started, began, retentionDays, revision, cached) =
            lock.withLock { (self.seconds, self.minutes, self.hours, self.boundaries,
                             self.session, self.visibleGaps(through: now), self.unavailable,
                             self.currentIssues, self.started, self.began, self.retentionDays, self.revision, self.liveCache) }
        // Decoding a rolling edge can touch 60 minute segments. Do that
        // on the reader's snapshot, outside the event ingestion lock.
        let (hours, aligned) = Self.reportHours(archivedHours, boundaries: edges,
                                                interval: summaryOnly ? nil : interval, now: now)
        var result = ActivityReport()
        let second = Int(now.timeIntervalSince1970)
        var recent: Int64 = 0, directoryRecent: Int64 = 0
        for (key, b) in seconds where key > second - 60 && key <= second {
            recent += (b.amount(root) ?? 0) - b.correction(root)
            directoryRecent += (b.amount(directory) ?? 0) - b.correction(directory)
        }
        let observedSeconds = max(1, min(60, now.timeIntervalSince(started)))
        result.rootRate = Double(recent) / observedSeconds
        result.directoryRate = Double(directoryRecent) / observedSeconds
        result.rootSession = session.amount(root) ?? 0
        if summaryOnly { return result }
        result.complete = interval.map { now.timeIntervalSince(started) >= $0 } ?? true
        var foldedHere = false
        var knownDirectories = Set<String>()
        func include(_ bucket: ActivityBucket) {
            let reading = bucket.reading(directory)
            foldedHere = foldedHere || reading.folded
            includeBucket(bucket)
            result.net += reading.amount ?? 0
            for (source, bytes) in reading.sources {
                result.sources[source, default: 0] += bytes
                if ActivityBucket.isCorrection(source) { result.correction += bytes }
            }
            result.limited = result.limited || bucket.limited
            for child in reading.children {
                if child.directory { knownDirectories.insert(child.path) }
                result.children[child.path, default: 0] += child.amount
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
            Self.buckets(seconds, from: cutoff + 1, through: second).forEach(include)
        case .some(let span) where span <= 3600:
            result.resolution = 60
            result.from = Date(timeIntervalSince1970: Double(cutoff / 60 * 60))
            Self.buckets(minutes, from: cutoff / 60, through: second / 60).forEach(include)
        default:
            result.resolution = 3600
            let start = aligned ? cutoff / 60 * 60 : firstHour * 3600
            result.from = Date(timeIntervalSince1970: Double(start))
            result.complete = Int(began.timeIntervalSince1970) <= cutoff && (interval ?? 0) <= Double(retentionDays * 86400)
            if !aligned && (interval ?? .infinity) <= 86400 { result.limited = true }
            Self.buckets(hours, from: firstHour, through: hour).forEach(include)
        }
        // A file name can be present on only one side of a compacted
        // move or deletion. Keep the owner balance and intact subdirectories.
        if foldedHere {
            result.children = result.children.filter { knownDirectories.contains($0.key) }
            result.limited = true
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
                          let delta = seconds[key]?.amount(directory), delta != 0 else { return nil }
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
