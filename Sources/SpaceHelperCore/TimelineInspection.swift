import Foundation

package struct TimelineCoverage: Codable, Equatable, Sendable {
    package let from: Date?
    package let through: Date?
    package let incomplete: Bool
    package let limited: Bool
    package var replayed: Bool?
}

package struct HistoricalDirectoryPage: Codable, Sendable {
    package struct Row: Codable, Equatable, Identifiable, Sendable {
        package let path: String
        package let estimatedBytes: Int64?
        package let detailsMissing: Bool
        package var id: String { path }

        package init(path: String, estimatedBytes: Int64?, detailsMissing: Bool) {
            self.path = path
            self.estimatedBytes = estimatedBytes
            self.detailsMissing = detailsMissing
        }
    }

    package let at: Date?
    package let directory: Row
    package let children: [Row]
    package var change: TimelineDirectoryChange?
    package var analysisID: UUID?
    package var coverageSummarized: Bool?
    package var estimateInterrupted: Bool?
}

package struct TimelineDirectoryChange: Codable, Sendable {
    package let coverage: TimelineCoverage
    package let net: Int64
    package let children: [String: Int64]
    package let unknownChildren: Set<String>
    package let directories: Set<String>?
}

/// A short-lived view of one selected bucket. Hold the decoded table for the
/// entire visit (even for a segment too large for the shared decode cache).
struct TimelineBucket: Sendable {
    /// Only facts about one bucket may cross the decode queue or be used
    /// in its cached listing. The rest of the selection stays with the reader.
    struct Projection: Equatable, Sendable {
        let byPath: Bool
        let timeline: Bool
        let bridged: Bool
        let invalidated: Bool

        init(_ bucket: ActivityBucket, byPath: Bool, history: TimelineHistory?) {
            let id = ObjectIdentifier(bucket.version)
            self.byPath = byPath
            timeline = history != nil
            bridged = history?.bridgedReplayBuckets.contains(id) == true
            invalidated = history?.opaqueBuckets.contains(id) == true
        }
    }

    let bucket: ActivityBucket
    let table: ActivitySegment.Tree?
    let opaque: Bool
    let bridged: Bool

    init(_ value: ActivityBucket, in history: TimelineHistory) {
        self.init(value, projection: Projection(value, byPath: history.byPath, history: history))
    }

    /// The rolling outline uses the same per-bucket path projection. It has
    /// no selection boundary or replay coverage to reconstruct.
    init(_ value: ActivityBucket, projection: Projection) {
        bridged = projection.bridged
        let byPath = projection.byPath
        if let segment = value.cold {
            let original = segment.tree()
            let projected = byPath ? original.countingEachPath() : original
            table = projected
            bucket = value
            opaque = projection.invalidated || (projection.timeline && value.limited && (segment.hasOpaqueTimelineTotals ||
                (original !== projected && projected.hasOpaqueTimelineTotals)))
        } else {
            bucket = byPath ? value.byPath : value
            table = nil
            opaque = projection.invalidated || (projection.timeline &&
                (value.hasOpaqueTimelineTotals || (byPath && bucket.hasOpaqueTimelineTotals)))
        }
    }

    func hasFoldedAncestor(of path: String, root: String) -> Bool {
        var current = path
        while current != root, let parent = PathRules.parentOfNormalizedPath(current) {
            if folded(parent) { return true }
            current = parent
        }
        return false
    }

    func folded(_ path: String) -> Bool {
        guard let table else { return bucket.folded.contains(path) }
        guard let id = table.find(path) else { return false }
        return table.nodes[id].flags & 4 != 0
    }

    func uncertain(_ path: String) -> Bool {
        func counts(_ source: String) -> Bool {
            !(bridged && source == ActivitySource.replay.rawValue) &&
                (ActivityBucket.isCorrection(source) || source == ActivitySource.restricted.rawValue)
        }
        if let table {
            guard let id = table.find(path) else { return false }
            return table.sources.contains { counts($0.key) && ($0.value[id] ?? 0) != 0 }
        }
        return bucket.sources.contains { counts($0.key) && ($0.value[path] ?? 0) != 0 }
    }

    func reading(_ path: String) -> ActivityBucket.Reading {
        guard let table else { return bucket.reading(path) }
        guard let id = table.find(path) else { return .init() }
        let node = table.nodes[id]
        var result = ActivityBucket.Reading(amount: node.flags & 1 != 0 ? node.bytes : nil,
                                            owner: node.flags & 2 != 0, folded: node.flags & 4 != 0)
        for i in node.first..<(node.first + node.count) where table.nodes[i].flags & 8 != 0 {
            let child = table.nodes[i]
            let directory = child.flags & 2 != 0 ||
                (child.first..<(child.first + child.count)).contains { table.nodes[$0].flags & 8 != 0 }
            result.children.append((table.spellings[i] ?? PathRules.join(path, table.component(i)), child.bytes, directory))
        }
        return result
    }

    struct Listing: Sendable {
        struct Key: Equatable, Sendable {
            let directory: String
            let root: String
            let limited: Bool
            let projection: Projection

            static func == (lhs: Key, rhs: Key) -> Bool {
                lhs.projection == rhs.projection && lhs.limited == rhs.limited && lhs.root == rhs.root &&
                    lhs.directory.utf8.elementsEqual(rhs.directory.utf8)
            }
        }

        let key: Key
        let reading: ActivityBucket.Reading
        let ancestorMissing: Bool
        let opaque: Bool
        let folded: [String]
        let uncertain: Set<String>

        var fitsCache: Bool {
            guard reading.children.count + folded.count <= 96 else { return false }
            let paths = reading.children.reduce(0) { $0 + $1.path.utf8.count + 96 }
            let folds = folded.reduce(0) { $0 + $1.utf8.count + 32 }
            return key.directory.utf8.count + key.root.utf8.count + paths + folds + uncertain.count * 64 <= 8192
        }
    }

    static func listing(_ directory: String, bucket: ActivityBucket, in history: TimelineHistory) -> Listing {
        let key = Listing.Key(directory: directory, root: history.root, limited: bucket.limited,
                              projection: Projection(bucket, byPath: history.byPath, history: history))
        func read() -> Listing {
            let view = TimelineBucket(bucket, projection: key.projection)
            let reading = view.reading(directory)
            var uncertain = Set<String>()
            if view.uncertain(directory) { uncertain.insert(directory) }
            for child in reading.children where child.directory && view.uncertain(child.path) {
                uncertain.insert(child.path)
            }
            return Listing(key: key, reading: reading, ancestorMissing: view.hasFoldedAncestor(of: directory, root: history.root),
                           opaque: view.opaque, folded: bucket.directTimelineFolds(at: directory, table: view.table),
                           uncertain: uncertain)
        }
        return bucket.cold?.listing(key, make: read) ?? read()
    }
}

/// Check both directions of overlap without comparing each displayed path
/// with every denied directory. Only a denied path or one of its ancestors
/// can invalidate the estimate for an otherwise readable sibling.
private struct TimelineRestrictions {
    let denied: Set<String>
    private var parents = Set<String>()

    init(_ denied: Set<String>) {
        self.denied = denied
        for path in denied {
            var candidate = path
            while let parent = PathRules.parentOfNormalizedPath(candidate) {
                // Byte-delimited components and Swift string prefixes can
                // differ around a leading combining mark. Use the same
                // containment rule as the rest of the timeline.
                if PathRules.contains(path, under: parent) { parents.insert(parent) }
                candidate = parent
            }
        }
    }

    func overlaps(_ path: String) -> Bool {
        guard !denied.isEmpty else { return false }
        if parents.contains(path) { return true }
        var item: String? = path
        while let p = item {
            if denied.contains(p) && PathRules.contains(path, under: p) { return true }
            item = PathRules.parentOfNormalizedPath(p)
        }
        return false
    }
}

package struct TimelineHistory: Sendable {
    let from: Int?
    let through: Int?
    let buckets: [ActivityBucket]
    let gap: Bool
    let unavailable: Set<String>
    let root: String
    package var pointResolution: Int?
    var opaqueBuckets: Set<ObjectIdentifier> = []
    var coverageSummarized = false
    var rollbackInterrupted: Bool?
    var replayed = false
    var bridgedReplayBuckets: Set<ObjectIdentifier> = []
    var byPath = false

    package var start: Date? { from.map { Date(timeIntervalSince1970: Double($0)) } }
    package var end: Date? { through.map { Date(timeIntervalSince1970: Double($0)) } }

    func overlapsUnavailable(_ path: String) -> Bool {
        unavailable.contains { PathRules.contains(path, under: $0) || PathRules.contains($0, under: path) }
    }

    func coverage(for path: String) -> TimelineCoverage {
        TimelineCoverage(from: start, through: end, incomplete: gap || coverageSummarized || overlapsUnavailable(path),
                         limited: buckets.contains(where: \.limited), replayed: replayed ? true : nil)
    }

    package func changes(in directory: String) throws -> TimelineDirectoryChange {
        try analysisSnapshot(directory: directory).summary
    }

    package func distribution(directory: String, sizes: [String: Int64], indexIssues: Set<String>) throws -> HistoricalDirectoryPage {
        var net: Int64 = 0
        var children = [String: Int64]()
        var directories = Set(sizes.keys.filter { $0 != directory })
        var hiddenChildren = false
        var ancestorMissing = false
        var folded = Set<String>()
        var uncertain = Set<String>()
        var uncertainParent = false
        var opaque = false

        for bucket in buckets {
            try Task.checkCancellation()
            let listing = TimelineBucket.listing(directory, bucket: bucket, in: self)
            opaque = opaque || listing.opaque
            ancestorMissing = ancestorMissing || listing.ancestorMissing
            let reading = listing.reading
            net += reading.amount ?? 0
            hiddenChildren = hiddenChildren || reading.folded
            uncertainParent = uncertainParent || listing.uncertain.contains(directory)
            uncertain.formUnion(listing.uncertain)
            folded.formUnion(listing.folded)
            directories.formUnion(listing.folded)
            for child in reading.children {
                children[child.path, default: 0] += child.amount
                if child.directory {
                    directories.insert(child.path)
                }
                // A former directory and a file at the same path cannot be
                // separated unless the ledger retained their directory node.
                else if child.amount != 0 { uncertain.insert(child.path) }
            }
        }
        let coverage = TimelineRestrictions(unavailable.union(indexIssues))
        let interrupted = rollbackInterrupted ?? gap
        func row(_ path: String, delta: Int64, missing: Bool, uncertain: Bool) -> HistoricalDirectoryPage.Row {
            let inaccessible = coverage.overlaps(path)
            let unknown = from == nil || interrupted || inaccessible || uncertain || opaque
            let (estimate, overflow) = (sizes[path] ?? 0).subtractingReportingOverflow(delta)
            let valid = !unknown && !overflow && estimate >= 0 && sizes[path] != nil
            return .init(path: path, estimatedBytes: valid ? estimate : nil,
                         detailsMissing: missing || inaccessible || opaque || (from == nil && !interrupted))
        }
        let parent = row(directory, delta: net, missing: hiddenChildren || ancestorMissing,
                         uncertain: ancestorMissing || uncertainParent)
        let rows = directories.map { path in
            row(path, delta: children[path] ?? 0, missing: ancestorMissing || hiddenChildren || folded.contains(path),
                uncertain: ancestorMissing || hiddenChildren || uncertain.contains(path))
        }.sorted {
            if $0.estimatedBytes != $1.estimatedBytes { return ($0.estimatedBytes ?? -1) > ($1.estimatedBytes ?? -1) }
            let order = $0.path.localizedStandardCompare($1.path)
            return order == .orderedSame ? $0.path < $1.path : order == .orderedAscending
        }
        return .init(at: start, directory: parent, children: rows,
                     coverageSummarized: coverageSummarized ? true : nil,
                     estimateInterrupted: interrupted ? true : nil)
    }

}

/// The visible rows can outlive both the query and its live index revision.
/// Retain only computed numbers for small results. For large ones, read the
/// requested folders from frozen columns and the original rollback buckets.
package struct HistoricalSizes: Sendable {
    private let direct: [String: Int64]
    private let deferred: Deferred?
    package let tableBytes: Int
    package var retainsIndex: Bool { deferred != nil }

    init(_ sizes: [String: Int64]) {
        direct = sizes
        deferred = nil
        tableBytes = sizes.keys.reduce(0) { $0 + $1.utf8.count + 96 }
    }

    init(query: HistoricalDirectoryQuery, index: IndexStore) throws {
        direct = try query.estimates(current: [:])
        deferred = Deferred(query: query, index: index)
        tableBytes = direct.keys.reduce(0) { $0 + $1.utf8.count + 96 }
    }

    // IndexStore memoizes name lookups. Serialize them on this snapshot
    // alone. No controller, event queue or mutable history is retained.
    private final class Deferred: @unchecked Sendable {
        let query: HistoricalDirectoryQuery
        private let index: IndexStore
        private let lock = NSLock()

        init(query: HistoricalDirectoryQuery, index: IndexStore) {
            self.query = query
            self.index = index
        }

        func sizes(for paths: [String]) throws -> [String: Int64] {
            let current = lock.withLock {
                Dictionary(uniqueKeysWithValues: index.activityDirectoryRows(paths).compactMap { row in
                    row.totals.map { (row.id, $0.allocatedSize) }
                })
            }
            try Task.checkCancellation()
            return try query.estimates(current: current)
        }
    }

    package func resolve(_ paths: some Sequence<String>) throws -> [String: Int64] {
        guard let deferred else { return direct }
        let directory = deferred.query.page.directory.path
        var requested = Set<String>()
        for path in paths {
            try Task.checkCancellation()
            guard path != directory, PathRules.parentOfNormalizedPath(path) != directory else { continue }
            requested.insert(path)
        }
        guard !requested.isEmpty else { return direct }
        return try deferred.sizes(for: Array(requested))
    }
}

extension IndexController {
    package func historicalDirectory(activity: SpaceActivity, directory: String, at: Date, through: Date?,
                                     stoppedAt: Date?, byPath: Bool) throws
        -> (page: HistoricalDirectoryPage, snapshot: HistoricalAnalysisSnapshot, sizes: HistoricalSizes) {
        try Task.checkCancellation()
        let (read, index, owner, sizes) = withPresentationStore { store in
            (activity.timelineRead(now: stoppedAt ?? Date()), store.copyForHistoricalSizes(),
             ObjectIdentifier(store), store.historicalDirectorySizes(at: directory))
        }
        try Task.checkCancellation()
        let query = try read.directoryQuery(directory: directory, at: at, through: through,
                                            sizes: sizes, issues: Set(index.uncoveredPaths(under: directory)),
                                            byPath: byPath)
        let tree = query.snapshot.tree
        let resolved: HistoricalSizes
        if query.page.at == nil || query.page.estimateInterrupted == true {
            resolved = try HistoricalSizes(query.estimates(current: [:]))
        } else if tree.deepFolderCount <= 4096 {
            // Keep each read short and reuse the live name cache where it
            // still describes this revision. A concurrent write changes only
            // the lookup source, never the time used to estimate a size.
            let paths = Array(query.snapshot.deepFolders)
            var current = [String: Int64]()
            for i in stride(from: 0, to: paths.count, by: 512) {
                try Task.checkCancellation()
                let batch = paths[i..<min(i + 512, paths.count)]
                let rows = withPresentationStore { live -> [SearchResult]? in
                    guard ObjectIdentifier(live) == owner, live.revision == index.revision else { return nil }
                    return live.activityDirectoryRows(batch)
                } ?? index.activityDirectoryRows(batch)
                for row in rows { current[row.id] = row.totals?.allocatedSize }
            }
            resolved = try HistoricalSizes(query.estimates(current: current))
        } else if tree.deepFolderCount <= 500_000, let current = try index.historicalDescendantSizes(in: tree, limit: 2048) {
            // A wide deleted subtree commonly leaves just a handful of
            // matching folders. Finish these and release the frozen columns.
            resolved = try HistoricalSizes(query.estimates(current: current))
        } else {
            resolved = try HistoricalSizes(query: query, index: index)
        }
        try Task.checkCancellation()
        return (query.page, query.snapshot, resolved)
    }
}

extension SpaceActivity.TimelineRead {
    /// The range ends at the last complete retained bucket. A point is the
    /// state before its bucket, with changes from that same bucket only.
    /// Earlier sizes always count changes by path, like the current sizes.
    package func directoryQuery(directory: String, at: Date, through: Date?, sizes: [String: Int64],
                                issues: Set<String>, byPath: Bool = false) throws -> HistoricalDirectoryQuery {
        let rollback: TimelineHistory
        let changes: TimelineHistory
        if let through {
            changes = history(from: at, through: through, byPath: byPath)
            let tail = history(from: changes.end ?? .distantFuture, through: nil, byPath: true)
            rollback = tail.start == changes.end ? tail : history(from: .distantFuture, through: nil)
        } else {
            rollback = history(from: at, through: nil, byPath: true)
            let start = rollback.start ?? .distantFuture
            changes = history(from: start, through: start + Double(rollback.pointResolution ?? 1), byPath: byPath)
        }
        var page = try rollback.distribution(directory: directory, sizes: sizes, indexIssues: issues)
        let snapshot = try changes.analysisSnapshot(directory: directory)
        page.change = snapshot.summary
        return HistoricalDirectoryQuery(page: page, snapshot: snapshot, rollback: rollback, issues: issues)
    }
}

package struct HistoricalDirectoryQuery: Sendable {
    package let page: HistoricalDirectoryPage
    package let snapshot: HistoricalAnalysisSnapshot
    let rollback: TimelineHistory
    let issues: Set<String>

    /// Only visit branches needed by the frozen outline. Current sizes must
    /// come from the same index revision as the original directory read.
    package func estimates(current: [String: Int64]) throws -> [String: Int64] {
        var result = Dictionary(uniqueKeysWithValues: page.children.compactMap { row in
            row.estimatedBytes.map { (row.path, $0) }
        })
        guard !current.isEmpty, page.at != nil, page.estimateInterrupted != true else { return result }
        let directory = page.directory.path
        let unavailable = TimelineRestrictions(issues.union(rollback.unavailable))
        var parents = Set<String>()
        var values = current
        for path in current.keys {
            try Task.checkCancellation()
            if unavailable.overlaps(path) {
                values[path] = nil
                continue
            }
            var cursor = PathRules.parentOfNormalizedPath(path)
            while let parent = cursor, parent != directory, parents.insert(parent).inserted {
                cursor = PathRules.parentOfNormalizedPath(parent)
            }
        }
        var folded = Set<String>()
        for bucket in rollback.buckets {
            try Task.checkCancellation()
            let view = TimelineBucket(bucket, in: rollback)
            guard !view.opaque, !view.hasFoldedAncestor(of: directory, root: rollback.root) else { return result }
            var stack = [(directory, view.reading(directory))]
            var reached = Set<String>()
            while let (parent, reading) = stack.popLast() {
                try Task.checkCancellation()
                if reading.folded { folded.insert(parent); continue }
                if bucket.limited { reached.insert(parent) }
                for child in reading.children where parents.contains(child.path) || values[child.path] != nil {
                    if parents.contains(child.path) { stack.append((child.path, view.reading(child.path))) }
                    guard let bytes = values[child.path] else { continue }
                    let (size, overflow) = bytes.subtractingReportingOverflow(child.amount)
                    if overflow || (!child.directory && child.amount != 0) ||
                        view.uncertain(child.path) {
                        values[child.path] = nil
                    } else { values[child.path] = size }
                }
            }
            // A fold may be the only surviving record for a parent. Probe
            // relevant ancestors directly, including those with no amount.
            if bucket.limited {
                for path in parents where view.folded(path) {
                    if let parent = PathRules.parentOfNormalizedPath(path), reached.contains(parent) {
                        folded.insert(path)
                    }
                }
            }
        }
        for (path, bytes) in values where bytes >= 0 {
            var cursor = PathRules.parentOfNormalizedPath(path)
            while let parent = cursor, !folded.contains(parent) {
                if parent == directory { result[path] = bytes; break }
                cursor = PathRules.parentOfNormalizedPath(parent)
            }
        }
        return result
    }
}
