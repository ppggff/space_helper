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

    func reading(_ path: String, byPath: Bool = false) -> Reading {
        if let cold { return cold.reading(path, byPath: byPath) }
        if byPath { return self.byPath.reading(path) }
        var result = Reading(amount: paths[path], owner: owners.contains(path), folded: folded.contains(path))
        for (source, values) in sources where !Self.isSourceDuplicate(source) { result.sources[source] = values[path] ?? 0 }
        for child in children(of: path) {
            result.children.append((child, paths[child] ?? 0, owners.contains(child) || !children(of: child).isEmpty))
        }
        return result
    }

    /// The same changes with every path counted at its full size.
    var byPath: ActivityBucket {
        if let cold {
            guard cold.hasDuplicateAllocation else { return self }
            return expanded().byPath
        }
        guard let duplicate = sources[Self.duplicateAllocationKey], !duplicate.isEmpty else { return self }
        var copy = self
        for (path, bytes) in duplicate {
            if copy.paths[path] == nil, copy.childrenByParent[path] == nil { copy.linkPath(path) }
            copy.paths[path, default: 0] += bytes
            copy.detail?.paths[path] = nil
        }
        for (key, values) in sources where Self.isSourceDuplicate(key) {
            let source = String(key.dropFirst(Self.sourceDuplicatePrefix.count))
            copy.sources[source, default: [:]].merge(values) { $0 + $1 }
        }
        return copy
    }

    func amount(_ path: String) -> Int64? {
        if let cold { return cold.amount(path) }
        return paths[path]
    }

    /// The same amount as `byPath` has, without converting the other paths.
    func amount(_ path: String, byPath: Bool) -> Int64? {
        guard byPath, let duplicate = duplicate(path) else { return amount(path) }
        return (amount(path) ?? 0) + duplicate
    }

    func samples(_ path: String, byPath: Bool) -> [HourDetail.Sample]? {
        byPath && duplicate(path) != nil ? nil : detail?.paths[path]
    }

    func duplicate(_ path: String) -> Int64? {
        if let cold { return cold.duplicate(path) }
        return sources[Self.duplicateAllocationKey]?[path]
    }

    func owns(_ path: String) -> Bool {
        if let cold { return cold.reading(path).owner }
        return owners.contains(path)
    }

    // Migrated samples can carry sparse path totals without the inclusive
    // ownership markers produced by the current ledger.
    var hasOpaqueTimelineTotals: Bool {
        guard limited else { return false }
        if let cold { return cold.hasOpaqueTimelineTotals }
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

    func directTimelineFolds(at path: String, table: ActivitySegment.Tree? = nil) -> [String] {
        guard limited else { return [] }
        if let cold {
            let tree = table ?? cold.tree()
            guard let index = tree.find(path) else { return [] }
            let node = tree.nodes[index]
            return (node.first..<(node.first + node.count)).compactMap { child in
                guard tree.nodes[child].flags & 4 != 0 else { return nil }
                return tree.spellings[child] ?? PathRules.join(path, tree.component(child))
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
        added = []
        keepsOnlyOwners = false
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
    // Once the directories alone fill the limit, a compaction drops every
    // file. The paths added since the last one are then all it has to visit.
    private var keepsOnlyOwners = false
    private var added: Set<String> = []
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
    static let duplicateAllocationKey = "duplicateAllocation"

    static func isCorrection(_ key: String) -> Bool {
        key != ActivitySource.restricted.rawValue && key != sharedAllocationKey && key != duplicateAllocationKey
            && !isSourceDuplicate(key)
    }

    // The part of the duplicate allocation from one source other than live
    // events, so that counting by path also restores the source.
    static let sourceDuplicatePrefix = duplicateAllocationKey + "."
    static func isSourceDuplicate(_ key: String) -> Bool { key.hasPrefix(sourceDuplicatePrefix) }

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
            if keepsOnlyOwners { added.insert(path) }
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
        for (path, delta) in posting.totals where delta != 0 || posting.duplicate[path] != nil {
            let directory = posting.directories.contains(path)
            if directory { owners.insert(path) }
            else if !folded.isEmpty, let parent = PathRules.parentOfNormalizedPath(path), folded.contains(parent) { continue }
            addPrepared(path, bytes: delta, source: source, chartOffset: directory ? offset : nil)
        }
        // These describe the path delta, independent of its event source.
        var details = [(Self.sharedAllocationKey, posting.possiblyShared), (Self.duplicateAllocationKey, posting.duplicate)]
        if source != .live { details.append((Self.sourceDuplicatePrefix + source.rawValue, posting.duplicate)) }
        for (key, values) in details {
            for (path, delta) in values where delta != 0 {
                guard paths[path] != nil || posting.directories.contains(path) else { continue }
                sources[key, default: [:]][path, default: 0] += delta
                if keepsOnlyOwners, paths[path] == nil { added.insert(path) }
            }
        }
    }

    mutating func merge(_ slice: ActivityBucket) {
        prepareMutation()
        keepsOnlyOwners = false
        added = []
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

    /// A single wide directory can overflow all three windows. When
    /// every file is new to all of them and its parent is mandatory, each
    /// file costs exactly one slot. The highest-ranked limit siblings
    /// already exceed the available slots (the root takes at least one).
    /// Thus every window drops a sibling and marks the same parent folded.
    static func rankedSiblings(_ posting: ActivityPosting, root: String, limit: Int,
                               buckets: [ActivityBucket?]) -> ActivityPosting? {
        guard posting.duplicate.isEmpty, posting.possiblyShared.isEmpty, posting.folded.isEmpty,
              posting.totals.count > limit * 2 + posting.directories.count else { return nil }
        let existing = buckets.compactMap { $0 }
        guard existing.allSatisfy({ $0.cold == nil && !$0.keepsOnlyOwners &&
            $0.compactAfter <= limit * 2 && $0.sources[duplicateAllocationKey] == nil }) else { return nil }
        var parent: String?
        var files: [(path: String, bytes: Int64)] = []
        var reduced = posting
        reduced.totals = [:]
        for (path, bytes) in posting.totals {
            if posting.directories.contains(path) {
                reduced.totals[path] = bytes
                continue
            }
            guard bytes != 0, let folder = PathRules.parentOfNormalizedPath(path),
                  parent == nil || parent == folder,
                  existing.allSatisfy({ $0.paths[path] == nil && $0.childrenByParent[path] == nil &&
                      !$0.owners.contains(path) }) else { return nil }
            parent = folder
            files.append((path, bytes))
        }
        guard let parent, parent == root || (reduced.totals[parent] ?? 0) != 0,
              existing.allSatisfy({ !$0.folded.contains(parent) }) else { return nil }
        // Siblings have the same root priority. The large-change threshold
        // is monotonic in magnitude, so the regular tie-break is sufficient.
        files.sort {
            $0.bytes.magnitude == $1.bytes.magnitude ? $0.path < $1.path : $0.bytes.magnitude > $1.bytes.magnitude
        }
        for file in files.prefix(limit) { reduced.totals[file.path] = file.bytes }
        return reduced
    }

    mutating func compact(root: String, limit: Int, preselected: Bool = false) {
        if cold != nil { self = expanded() }
        guard preselected || (paths.count > limit * 2 && (compactLimit != limit || paths.count > compactAfter)) else { return }
        version = Version()
        // Directory balances are mandatory. Once they fill the budget,
        // ranking files cannot change the survivors. A minute rolling into
        // a smaller boundary bucket can reuse its incremental index too.
        let ownerCount = owners.count + (owners.contains(root) ? 0 : 1)
        if ownerCount >= limit, keepsOnlyOwners, added.count <= owners.count {
            dropAddedFiles(root: root)
            compactLimit = limit
            compactAfter = ownerCount + limit
            return
        }
        compactLimit = limit
        var kept = owners
        kept.insert(root)
        keepsOnlyOwners = kept.count >= limit
        added = []
        if keepsOnlyOwners {
            // A decoded bucket has no incremental state. Recreate only
            // the sparse removals, including source-only balances. For
            // dense removals rebuild below to release excess capacity.
            if paths.count - owners.count <= paths.count / 4 {
                added = Set(paths.keys.filter { !kept.contains($0) })
                for values in sources.values {
                    for key in values.keys where !kept.contains(key) { added.insert(key) }
                }
                dropAddedFiles(root: root)
                compactAfter = kept.count + limit
                return
            }
        } else {
            // Rank once per entry. Sorting must not derive parents or look up
            // dictionary values on every comparison.
            let direct = Set(children(of: root))
            let duplicate = sources[Self.duplicateAllocationKey] ?? [:]
            var ranked = paths.map { path, bytes in
                // A path can matter by either measure.
                let magnitude = max(bytes.magnitude, (bytes + (duplicate[path] ?? 0)).magnitude)
                // A wide root must not crowd a large nested branch out of the
                // history. Rank changes at the smallest preset ahead of tiny peers.
                return (path: path, top: path == root || direct.contains(path) || magnitude >= 100_000_000,
                        magnitude: magnitude)
            }
            ranked.sort {
                if $0.top != $1.top { return $0.top }
                return $0.magnitude == $1.magnitude ? $0.path < $1.path : $0.magnitude > $1.magnitude
            }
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
        }
        var discarded = false
        for path in paths.keys where !kept.contains(path) {
            discarded = true
            if let parent = PathRules.parentOfNormalizedPath(path) { folded.insert(parent) }
        }
        compactAfter = kept.count + limit
        guard discarded else {
            if keepsOnlyOwners { added = Set(sources.values.flatMap { $0.keys.filter { !kept.contains($0) } }) }
            return
        }
        paths = paths.filter { kept.contains($0.key) }
        sources = sources.mapValues { values in values.filter { kept.contains($0.key) } }
        rebuildChildIndex()
        limited = true
    }

    private mutating func dropAddedFiles(root: String) {
        // A path whose changes cancel out can have a source without a total.
        added.subtract(owners)
        added.remove(root)
        let dropped = added.filter { paths.removeValue(forKey: $0) != nil }
        guard !dropped.isEmpty else { return }
        limited = true
        for source in Array(sources.keys) {
            for path in added { sources[source]?.removeValue(forKey: path) }
        }
        added.removeAll(keepingCapacity: true)
        var unlinked: [String: Set<String>] = [:]
        for path in dropped {
            guard let parent = PathRules.parentOfNormalizedPath(path) else { continue }
            folded.insert(parent)
            if childrenByParent[path] == nil { unlinked[parent, default: []].insert(path) }
        }
        // Intermediate nodes without a change of their own go with their last child.
        while !unlinked.isEmpty {
            var next: [String: Set<String>] = [:]
            for (parent, gone) in unlinked {
                childrenByParent[parent]?.removeAll { gone.contains($0) }
                guard childrenByParent[parent]?.isEmpty == true else { continue }
                childrenByParent[parent] = nil
                if paths[parent] == nil, let above = PathRules.parentOfNormalizedPath(parent) {
                    next[above, default: []].insert(parent)
                }
            }
            unlinked = next
        }
    }
}

extension ActivityBucket {
    func moved(by move: PathMove) -> ActivityBucket {
        if let cold, let segment = try? cold.moved(by: move) {
            var result = ActivityBucket()
            result.version.publish(segment)
            result.adoptSegment()
            result.limited = limited
            result.detail = detail
            result.detail?.paths = move.keys(detail?.paths ?? [:])
            return result
        }
        let raw = expanded()
        var result = ActivityBucket(paths: move.keys(raw.paths), owners: move.paths(raw.owners),
                                    folded: move.paths(raw.folded), sources: raw.sources.mapValues(move.keys))
        result.limited = raw.limited
        result.detail = raw.detail
        result.detail?.paths = move.keys(raw.detail?.paths ?? [:])
        // A stored history is much larger with every bucket expanded.
        if cold != nil, let segment = try? ActivitySegment(bucket: result) {
            result.version.publish(segment)
            result.adoptSegment()
        }
        return result
    }
}

struct MonitoringGap: Codable, Sendable {
    var start: Date
    var end: Date
    // Older readers still see the original interruption. Only a verified
    // replay can join its endpoints for allocation rollback.
    var replayVerifiedAt: Date?
}

private extension Array where Element == MonitoringGap {
    // The exact times within a replay remain unknown. Only a selection
    // spanning both the gap and all of its corrections has a known net.
    func netCoverage(from: Date, through: Date, requestedFrom: Date) -> (missing: Bool, replayed: Bool) {
        var replayed = false
        for gap in self where gap.start < through {
            guard let verified = gap.replayVerifiedAt, verified >= gap.end else {
                if gap.end > from { return (true, false) }
                continue
            }
            if verified <= Swift.min(from, requestedFrom) { continue }
            guard Swift.max(from, requestedFrom) <= gap.start, through >= verified else { return (true, false) }
            replayed = true
        }
        return (false, replayed)
    }
}

private struct StoppedActivity: Codable, Sendable {
    var started: Date
    var seconds: [Int: ActivityBucket]
    // Holds the root total only. Versions that kept every path here still
    // require the key.
    var session: ActivityBucket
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
    var pendingDuplicate: [String: Int64]?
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

extension ActivityArchive {
    /// The history of the same folder under another path.
    package func moved(to path: String) -> ActivityArchive {
        guard path != root else { return self }
        let move = PathMove(from: root, to: path)
        var result = self
        result.root = path
        // The first entry identifies the journal. The rest are sorted exclusions.
        result.scope = scope.prefix(1) + scope.dropFirst().map(move.callAsFunction).sorted()
        result.hours = hours.mapValues { $0.moved(by: move) }
        result.minutes = minutes.mapValues { $0.moved(by: move) }
        result.unavailable = unavailable.mapValues(move.paths)
        result.boundaries = boundaries?.moved(by: move)
        result.anchors = anchors?.map { anchor in
            var anchor = anchor
            anchor.direct = move.keys(anchor.direct)
            anchor.duplicate = move.keys(anchor.duplicate)
            return anchor
        }
        result.pendingOverlap = pendingOverlap.map(move.keys)
        result.pendingDuplicate = pendingDuplicate.map(move.keys)
        if let stopped {
            result.stopped = StoppedActivity(started: stopped.started, seconds: stopped.seconds.mapValues { $0.moved(by: move) },
                                             session: stopped.session.moved(by: move))
        }
        return result
    }
}

public struct ActivityTrendPoint: Codable, Equatable, Sendable {
    public let date: Date
    public let deltaBytes: Int64
    public let netBytes: Int64
    // Drawing deltas span retained points. A tooltip describes one observation.
    var originalDelta: Int64? = nil
    package var observationDelta: Int64 { originalDelta ?? deltaBytes }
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
            ActivityTrendPoint(date: $0.date, deltaBytes: $0.deltaBytes, netBytes: $0.netBytes - baseline, originalDelta: $0.originalDelta)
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
    /// What the sizes of the paths changed by beyond the space used on disk,
    /// because several paths share the same blocks.
    public var duplicateAllocationDelta: Int64 { sources[ActivityBucket.duplicateAllocationKey] ?? 0 }
    package static var sharedAllocationKey: String { ActivityBucket.sharedAllocationKey }
    package static var duplicateAllocationKey: String { ActivityBucket.duplicateAllocationKey }
    /// Set when the amounts count every path at its full size.
    public var byPath: Bool?
    public var correction: Int64 = 0
    public var rootSession: Int64 = 0
    public var rootRate: Double = 0
    /// Only a full minute of continuous second buckets can support the live rate.
    /// Older services omit this field. Never infer coverage from the selected chart range.
    public var rateWindowStart: Date?
    public var directoryRate: Double = 0
    public var children: [String: Int64] = [:]
    public var trend: ActivityTrend?
    public var complete = true
    public var limited = false
    public var resolution = 1
    public var from = Date.distantPast
    public var gap = false
    public var replayed: Bool?
    public var incompleteCoverage = false
}

/// An inclusive history tree, assembled once outside the index read lock.
package struct DirectoryActivityWindow: Sendable {
    fileprivate var directory: String
    private let coverageRoot: String
    package var net: Int64 { totals[directory] ?? 0 }
    fileprivate var pathCount: Int { totals.count }

    // A path count alone penalizes short names and retains very long names.
    // Bound the retained projections by both rows and estimated key storage.
    fileprivate var cacheCost: Int? {
        guard totals.count <= 131_072 else { return nil }
        var bytes = folded.reduce(0) { $0 + $1.utf8.count + 64 }
        for path in totals.keys {
            bytes += path.utf8.count + 160
            if bytes > 32 * 1024 * 1024 { return nil }
        }
        return bytes
    }

    func needsSnapshot(minimum: UInt64) -> Bool {
        // Above the result-cache budget even a single refresh can be costly.
        guard pathCount > 4096 else { return false }
        if minimum == 0 || pathCount > 131_072 { return true }
        var count = 0
        for delta in totals.values where delta.magnitude >= minimum {
            count += 1
            if count > 4096 { return true }
        }
        return false
    }

    fileprivate var identity = UUID()
    private var totals: [String: Int64] = [:]
    private var children: [String: [String]] = [:]
    private var folded = Set<String>()

    fileprivate init(directory: String) {
        self.directory = directory
        coverageRoot = directory
    }

    // If the latest bucket contributes less than the floor, the closed prefix must
    // supply the rest. Keep that smaller set plus the latest bucket's candidates.
    fileprivate func narrowed(latest: ActivityBucket?, byPath: Bool, minimum: UInt64, selection: inout RapidProjection) -> Self {
        let cutoff = max(minimum, 1) - (selection.floor - 1)
        selection.parents = [directory]
        if let latest { selection.consider(latest, byPath: byPath) }
        for (path, value) in totals where path != directory && value.magnitude >= cutoff {
            if Task.isCancelled { return self }
            var cursor = PathRules.parentOfNormalizedPath(path)
            while let parent = cursor, selection.parents.insert(parent).inserted {
                cursor = PathRules.parentOfNormalizedPath(parent)
            }
        }
        var result = DirectoryActivityWindow(directory: directory)
        result.folded = folded
        result.totals[directory] = net
        for parent in selection.parents {
            guard let list = children[parent] else { continue }
            if Task.isCancelled { return self }
            for path in list {
                let amount = totals[path] ?? 0
                guard amount != 0 || selection.parents.contains(path) else { continue }
                result.children[parent, default: []].append(path)
                result.totals[path] = amount
            }
        }
        return result
    }

    fileprivate mutating func project(_ buckets: ArraySlice<ActivityBucket>, _ selection: RapidProjection, byPath: Bool) {
        guard !buckets.isEmpty else { return }
        identity = UUID()
        for raw in buckets {
            if Task.isCancelled { return }
            if let cold = raw.cold {
                cold.tree().project(selection, byPath: byPath) { path, parent, amount, collapsed in
                    if collapsed { folded.insert(path) }
                    if let parent, totals[path] == nil { children[parent, default: []].append(path) }
                    totals[path, default: 0] += amount
                }
                continue
            }
            let b = byPath ? raw.byPath : raw
            if b.folded.contains(directory) { folded.insert(directory) }
            totals[directory, default: 0] += b.paths[directory] ?? 0
            var pending = [directory]
            while let parent = pending.popLast() {
                if Task.isCancelled { return }
                for child in b.children(of: parent) {
                    let delta = b.paths[child] ?? 0
                    let descend = !b.children(of: child).isEmpty && selection.parents.contains(child)
                    guard delta != 0 || descend else { continue }
                    if totals[child] == nil { children[parent, default: []].append(child) }
                    totals[child, default: 0] += delta
                    if descend { pending.append(child) }
                }
            }
        }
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
        var located = [(path: String, node: IndexStore.ActivityNode)]()
        var entries = locatePaths(in: store, minimum: minimum, smart: smart, maxDepth: maxDepth, located: &located)
        guard !entries.isEmpty else { return ([:], []) }
        let current = located.isEmpty ? store.activityDirectoryRows(entries.keys)
            : store.activityDirectoryRows(located: located, matching: entries)
        var rows = adjust(current)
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
                             maxDepth: Int?, located: inout [(path: String, node: IndexStore.ActivityNode)]) -> [String: Entry] {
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
        var output = [String: Entry]()
        var branches = [String: RapidBranch]()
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
                let siblings = children[path] ?? []
                for (index, child) in siblings.enumerated() {
                    if index.isMultiple(of: 8192) {
                        store.prepareActivityChildren(siblings[index...].prefix(8192), of: node)
                    }
                    let change = totals[child] ?? 0
                    if change == 0 && children[child] == nil { continue }
                    guard let next = store.activityChild(child, of: node) else { continue }
                    if next.kind == .directory {
                        branches[path, default: RapidBranch()].childNet += change
                        stack.append((child, next, depth + 1, false))
                    } else if next.kind == .file, change != 0, !store.accessDenied(at: child) {
                        // Files of either sign belong to the containing directory.
                        // Apply the threshold only after adding their net changes.
                        branches[path, default: RapidBranch()].files += change
                        if depth == 0 { directFiles.append(next) }
                    }
                }
                continue
            }
            var branch = branches.removeValue(forKey: path) ?? RapidBranch()
            // At the scope root only attribute identifiable direct files.
            // Missing paths and unrelated small branches stay in the unlisted balance.
            if depth == 0 {
                if !folded.contains(path), qualifies(branch.files) {
                    output[path] = Entry(delta: branch.files, remainder: true, remainingTotals: store.activityFileTotals(directFiles[...]))
                    located.append((path, node))
                }
                continue
            }
            guard let parent = PathRules.parentOfNormalizedPath(path) else { continue }
            var up = branches[parent] ?? RapidBranch()
            branch.finish(path: path, delta: delta, parentDelta: totals[parent] ?? 0,
                          minimum: minimum, smart: smart, output: &output, up: &up)
            if output[path] != nil { located.append((path, node)) }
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
    let root: String
    private var started: Date
    private var sessionBytes: Int64 = 0
    private var seconds: [Int: ActivityBucket] = [:]
    private var minutes: [Int: ActivityBucket] = [:]
    private var boundaries = ActivityBoundaries()
    private var lastSecond = Int.min
    private var hours: [Int: ActivityBucket] = [:]
    private var gaps: [MonitoringGap] = []
    private var unavailable: [Int: Set<String>] = [:]
    private var currentIssues: Set<String> = []
    private var issuesSince: Int?
    private var began: Date
    private var retentionDays = 7
    private var skipStartupCorrections = false
    private var changingScope = false
    private var anchors: [ActivityAnchor] = []
    private var durableCheckpoint: UUID?
    private var durableBase: UUID?
    private var startupOverlap = ActivityOverlap()
    private var recoveryStart: Date?
    private var deliveryStart: Date?
    private var uncertainRecoveryStart: Date? {
        guard let deliveryStart else { return recoveryStart }
        return min(deliveryStart, recoveryStart ?? deliveryStart)
    }
    private var pendingRestartGap: MonitoringGap?
    // The last minute (or second) can straddle HistoryDone. Only this
    // writer can attest that it contains no later replay postings. Frozen
    // readers keep the proof with their buckets; a reload starts without it.
    private var lastReplayPosting: Date?
    private var verifiedReplayTail: Date?

    func markIndexFreeze(savedAt: Date? = nil, fallbackDate: Date? = nil, eventID: UInt64, records: Int,
                         allocated: Int64, checkpointID: UUID? = nil, alternate: (Date, UUID)? = nil) {
        lock.withLock {
            guard records > 0 else { return }
            let anchor = ActivityAnchor(savedAt: savedAt, fallbackDate: fallbackDate, eventID: eventID, records: records,
                                        allocated: allocated, direct: startupOverlap.direct,
                                        duplicate: startupOverlap.duplicate, checkpointID: checkpointID)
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
                                        allocated: allocated, direct: startupOverlap.direct,
                                        duplicate: startupOverlap.duplicate, checkpointID: checkpointID)
            anchors.removeAll { checkpointID != nil && $0.checkpointID == checkpointID }
            anchors.append(anchor)
        }
    }

    package func markHistoryUnavailable(since: Date?) {
        lock.withLock {
            let start = since ?? started.addingTimeInterval(-Double(retentionDays * 86400))
            recoveryStart = min(start, recoveryStart ?? start)
            pendingRestartGap = nil
            revision &+= 1
        }
    }

    // A dropped callback has a closed interval of its own. Do not end an
    // outstanding probe or startup gap. A marker can outlive cleared history.
    func recordDeferredGap(_ gap: MonitoringGap) {
        lock.withLock {
            let start = max(began, gap.start)
            guard start < gap.end, !gaps.contains(where: { $0.start <= start && $0.end >= gap.end }) else { return }
            // Merging another loss into this interval destroys its provenance.
            if gaps.contains(where: { $0.end >= start && $0.start <= gap.end }) { pendingRestartGap = nil }
            gaps = Self.visibleGaps(gaps, start, through: gap.end)
            revision &+= 1
        }
    }

    // A quiet volume may not send another ordinary event for hours. Close
    // only the probe interval on confirmation. A concurrent replay keeps
    // its own open interval, cursor and startup accounting.
    func noteDeliveryGap(since start: Date, confirmedAt end: Date?) {
        lock.withLock {
            let since = min(start, deliveryStart ?? start)
            if let end, since < end {
                gaps = Self.visibleGaps(gaps, since, through: end)
                deliveryStart = nil
            } else {
                deliveryStart = since
            }
            pendingRestartGap = nil
            revision &+= 1
        }
    }

    private func visibleGaps(through now: Date) -> [MonitoringGap] {
        Self.visibleGaps(gaps, uncertainRecoveryStart, through: now)
    }

    // Readers freeze both fields together, then sort and merge on their
    // snapshot so a gap during recovery cannot extend the writer's wait.
    private static func visibleGaps(_ gaps: [MonitoringGap], _ uncertainRecoveryStart: Date?,
                                    through now: Date) -> [MonitoringGap] {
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
            var session = ActivityBucket()
            if stopped, sessionBytes != 0 { session.add(root, bytes: sessionBytes, source: .live) }
            return ActivityArchive(root: root, scope: scope, fileSystemVolumeUUID: fileSystemVolumeUUID, began: began, saved: now,
                                   hours: hours, minutes: minutes, gaps: visibleGaps(through: now), unavailable: unavailable,
                                   eventID: eventID, records: records, allocated: allocated,
                                   boundaries: boundaries, anchors: anchors.isEmpty ? nil : anchors,
                                   pendingOverlap: startupOverlap.isEmpty ? nil : startupOverlap.direct,
                                   pendingDuplicate: startupOverlap.duplicate.isEmpty ? nil : startupOverlap.duplicate,
                                   writeOrder: archiveSequence, stopped: stopped ? StoppedActivity(started: started, seconds: seconds, session: session) : nil)
        }
    }

    public enum Restoration: String, Sendable {
        case incompatible, exact, anchored, indexAhead, unverified
    }

    @discardableResult
    public func restore(_ archive: ActivityArchive, scope: [String], fileSystemVolumeUUID: String? = nil,
                        eventID: UInt64, records: Int, allocated: Int64, stopped: Bool = false, indexSavedAt: Date? = nil,
                        checkpointID: UUID? = nil, preserveScopeHistory: Bool = false) -> Restoration {
        lock.withLock {
            hasShortHistory = !stopped
            guard archive.root == root, archive.began <= archive.saved else { return .incompatible }
            let sameJournalScope = archive.scope == scope
            let changed = archive.scope.dropFirst() != scope.dropFirst()
            if let savedVolumeUUID = archive.fileSystemVolumeUUID, let fileSystemVolumeUUID {
                // The first scope entry identifies the FSEvents journal. The rest are exclusions.
                guard savedVolumeUUID == fileSystemVolumeUUID else { return .incompatible }
                if changed {
                    guard preserveScopeHistory, !savedVolumeUUID.isEmpty,
                          let journal = scope.first, !journal.isEmpty, journal != "unknown",
                          archive.scope.first == journal else { return .incompatible }
                }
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
            gaps = archive.gaps
            lastReplayPosting = nil
            verifiedReplayTail = nil
            pendingRestartGap = nil
            unavailable = archive.unavailable
            if archive.saved < started {
                gaps.append(MonitoringGap(start: archive.saved, end: started))
                if gaps.count > 1024 {
                    let combined = MonitoringGap(start: gaps[0].start, end: gaps[1].end)
                    gaps.replaceSubrange(0..<2, with: [combined])
                }
            }
            // The prior time buckets keep their original scope. A saved
            // checkpoint from that scope cannot bridge the new baseline.
            changingScope = changed
            anchors = changed ? [] : (archive.anchors ?? []).filter { $0.checkpointID != nil }
            startupOverlap = ActivityOverlap()
            recoveryStart = nil
            deliveryStart = nil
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
                recoveryStart = min(archive.saved, indexSavedAt ?? archive.saved)
            }
            if let anchor, !exact || indexSavedAt != nil || checkpointID != nil {
                startupOverlap = anchor.overlap
            } else if exact, let pending = archive.pendingOverlap,
                      pending.allSatisfy({ PathRules.contains($0.key, under: root) && $0.value != Int64.min }) {
                startupOverlap = ActivityOverlap(direct: pending, duplicate: archive.pendingDuplicate ?? [:])
            }
            prune(at: Int(started.timeIntervalSince1970))
            // A normal launch starts a new live session. Only a matching, frozen
            // index may rehydrate the previous session and its second buckets.
            if stopped, exact, startupOverlap.isEmpty, let frozen = archive.stopped,
               archive.saved == started, frozen.started <= archive.saved {
                started = frozen.started
                seconds = frozen.seconds
                sessionBytes = frozen.session.amount(root) ?? 0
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
            changingScope = false
            if uncertainRecoveryStart != nil {
                gaps = visibleGaps(through: now)
                recoveryStart = nil
                deliveryStart = nil
                revision &+= 1
            }
            // A path can return to its checkpoint size while offline. In that
            // case replay produces no mutation for it; settle its prior delta.
            guard !startupOverlap.isEmpty else { return }
            let copies = startupOverlap.duplicate.mapValues { -$0 }
            let remaining = startupOverlap.direct.mapValues { -$0 }.merging(copies.mapValues { _ in 0 }) { bytes, _ in bytes }
            startupOverlap = ActivityOverlap()
            commitLocked(remaining, source: .recovery, limited: true, now: now, owners: Set(remaining.keys),
                         possiblyShared: copies, duplicate: copies)
        }
    }

    @discardableResult
    func verifyRestartReplay(now: Date = Date(), deferred: MonitoringGap? = nil) -> Bool {
        lock.withLock {
            guard let pendingRestartGap, uncertainRecoveryStart == nil, !skipStartupCorrections,
                  startupOverlap.isEmpty, now >= pendingRestartGap.end else { return false }
            // Only the original checkpoint of this session can establish the
            // baseline. Never resolve an older, merged or intervening gap.
            let index = gaps.count - (deferred == nil ? 1 : 2)
            guard index >= 0, gaps[index].start == pendingRestartGap.start,
                  gaps[index].end == pendingRestartGap.end, gaps[index].replayVerifiedAt == nil else { return false }
            if let deferred {
                guard deferred.start >= pendingRestartGap.end, deferred.end <= now,
                      deferred.start < deferred.end, gaps[index + 1].start == deferred.start,
                      gaps[index + 1].end == deferred.end, gaps[index + 1].replayVerifiedAt == nil else { return false }
                gaps[index + 1].replayVerifiedAt = now
            }
            gaps[index].replayVerifiedAt = now
            self.pendingRestartGap = nil
            if let lastReplayPosting, lastReplayPosting <= now { verifiedReplayTail = now }
            revision &+= 1
            return true
        }
    }

    public func clear(now: Date = Date()) {
        lock.withLock {
            restrictedBaselines.removeAll()
            startupOverlap = ActivityOverlap()
            anchors.removeAll()
            recoveryStart = nil
            deliveryStart = nil
            pendingRestartGap = nil
            lastSecond = Int.min
            skipStartupCorrections = false
            changingScope = false
            revision &+= 1
            began = now
            started = now
            sessionBytes = 0
            boundaries = ActivityBoundaries()
            minutes = [:]; seconds = [:]; hours = [:]; gaps = []; unavailable = [:]
            lastReplayPosting = nil
            verifiedReplayTail = nil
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
                now: Date = Date(), owners: Set<String> = [], possiblyShared: [String: Int64] = [:],
                duplicate: [String: Int64] = [:], timing: EventTailTiming? = nil) {
        guard !changes.isEmpty else { return }
        timing?.historyRequested = DispatchTime.now().uptimeNanoseconds
        lock.withLock {
            timing?.historyAcquired = DispatchTime.now().uptimeNanoseconds
            if changingScope && source == .coverage { return }
            if skipStartupCorrections && (source == .replay || source == .recovery) { return }
            guard !startupOverlap.isEmpty, source != .restricted else {
                commitLocked(changes, source: source, limited: limited, now: now, owners: owners,
                             possiblyShared: possiblyShared, duplicate: duplicate)
                return
            }
            var adjusted = changes
            var folded = owners
            var comparableSharing = possiblyShared
            var comparableDuplicate = duplicate
            var settled = Set<String>()
            for (path, bytes) in changes where bytes != 0 || duplicate[path] != nil {
                let owner = path == root || owners.contains(path) ? path : PathRules.parentOfNormalizedPath(path) ?? root
                if let overlap = startupOverlap.take(owner) {
                    adjusted[owner, default: 0] -= overlap.bytes
                    if overlap.duplicate != 0 { comparableDuplicate[owner, default: 0] -= overlap.duplicate }
                    folded.insert(owner)
                    settled.insert(owner)
                }
            }
            if !settled.isEmpty {
                // Part of these changes is in the history already, without what
                // may be shared. Only the known duplicates stay comparable.
                func isSettled(_ path: String) -> Bool {
                    settled.contains(path) || PathRules.parentOfNormalizedPath(path).map(settled.contains) == true
                }
                comparableSharing = comparableSharing.filter { !isSettled($0.key) }
                for (path, copies) in comparableDuplicate where isSettled(path) { comparableSharing[path] = copies }
            }
            commitLocked(adjusted, source: source, limited: limited || !folded.isEmpty, now: now,
                         owners: folded, possiblyShared: comparableSharing, duplicate: comparableDuplicate)
        }
    }

    private func commitLocked(_ changes: [String: Int64], source: ActivitySource, limited: Bool,
                              now: Date, owners: Set<String>, possiblyShared: [String: Int64] = [:],
                              duplicate: [String: Int64] = [:]) {
        let posting = ActivityPosting(changes, root: root, owners: owners, possiblyShared: possiblyShared, duplicate: duplicate)
        guard !posting.duplicate.isEmpty || posting.totals.values.contains(where: { $0 != 0 }) else { return }
        if source != .restricted {
            for i in anchors.indices { anchors[i].add(changes, duplicate: duplicate, owners: owners, root: root) }
        }
        recordLocked(posting, source: source, limited: limited, now: now)
    }

    private func recordLocked(_ posting: ActivityPosting, source: ActivitySource, limited: Bool, now: Date) {
        if source == .replay {
            lastReplayPosting = max(lastReplayPosting ?? now, now)
            verifiedReplayTail = nil
        }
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
            if second >= Int(started.timeIntervalSince1970) { sessionBytes &+= posting.totals[root] ?? 0 }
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
        let hour = second / 3600, minute = second / 60
        // Large live bursts and corrections can otherwise sort the same
        // siblings three times. Share only identical inputs. Later writes
        // detach through prepareMutation and Swift COW.
        let share = (source == .live || source == .calibration) && posting.totals.count > 2048
        let reuseHour = share && Self.sameInput(hours[hour], minutes[minute])
        let reuseMinute = share && Self.sameInput(minutes[minute], seconds[second])
        let reduced = share && !(reuseHour && reuseMinute)
            ? ActivityBucket.rankedSiblings(posting, root: root, limit: 1024,
                                            buckets: [hours[hour], minutes[minute], seconds[second]]) : nil
        let input = reduced ?? posting
        hours[hour, default: ActivityBucket()].post(input, source: source, limited: limited, offset: second % 3600)
        sessionBytes &+= posting.totals[root] ?? 0
        hours[hour]?.compact(root: root, limit: 1024, preselected: reduced != nil)
        if reuseHour {
            minutes[minute] = hours[hour]
            minutes[minute]?.detail = nil
        } else {
            minutes[minute, default: ActivityBucket()].post(input, source: source, limited: limited)
            minutes[minute]?.compact(root: root, limit: 1024, preselected: reduced != nil)
        }
        if reuseMinute {
            seconds[second] = minutes[minute]
        } else {
            seconds[second, default: ActivityBucket()].post(input, source: source, limited: limited)
            seconds[second]?.compact(root: root, limit: 1024, preselected: reduced != nil)
        }
        if boundaries.closed[hour] != nil {
            boundaries.postLate(posting, minute: minute, currentHour: hour, source: source,
                                limited: limited, root: root, minuteBucket: minutes[minute])
        }
    }

    private static func sameInput(_ lhs: ActivityBucket?, _ rhs: ActivityBucket?) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        return lhs.cold == nil && rhs.cold == nil && lhs.version === rhs.version && lhs.limited == rhs.limited
    }

    public func trendHistoryStart(now: Date = Date()) -> Date {
        lock.withLock { trendHistoryStart(atHour: Int(now.timeIntervalSince1970) / 3600) }
    }

    private func trendHistoryStart(atHour hour: Int) -> Date {
        max(began, Date(timeIntervalSince1970: Double((hour - retentionDays * 24) * 3600)))
    }

    public func chartHistory(directory: String, now: Date = Date(), byPath: Bool = false) -> ActivityTrendHistory {
        let second = Int(now.timeIntervalSince1970)
        let (hours, minutes, seconds, rawGaps, pendingGap, earliest, started, closed) = lock.withLock {
            (self.hours, self.minutes, self.seconds, self.gaps, self.uncertainRecoveryStart, trendHistoryStart(atHour: second / 3600), self.started, boundaries.closed)
        }
        let gaps = Self.visibleGaps(rawGaps, pendingGap, through: now)
        return Self.timeline(directory, hours: hours, minutes: minutes, seconds: seconds, gaps: gaps,
                             earliest: earliest, started: started, now: now, byPath: byPath, closed: closed)
    }

    private static func timeline(_ directory: String, hours: [Int: ActivityBucket], minutes: [Int: ActivityBucket],
                                 seconds: [Int: ActivityBucket], gaps: [MonitoringGap],
                                 earliest: Date, started: Date, now: Date, byPath: Bool,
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
            guard let bucket = hours[hour], let total = bucket.amount(directory, byPath: byPath) else { continue }
            // Downsampling can remove the last point before a rolling
            // boundary. Restore only missing minute-end levels, keeping
            // the original extrema and their timestamps.
            if let slices = closed[hour], bucket.owns(directory) {
                let samples = bucket.samples(directory, byPath: byPath) ?? []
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
                    expected += slices[hour * 60 + offset]?.amount(directory, byPath: byPath) ?? 0
                    append(base + end - 1, expected - previous)
                    previous = expected
                }
                continue
            }
            if let samples = bucket.samples(directory, byPath: byPath), samples.last?.level == total {
                var previous: Int64 = 0
                // A thinned series can skip the level at the window's start.
                let rebased = base < lower && lower >= minuteStart
                if rebased {
                    previous = minutes.reduce(total) { left, minute in
                        minute.key / 60 == hour && minute.key >= lower / 60 ? left - (minute.value.amount(directory, byPath: byPath) ?? 0) : left
                    }
                }
                for sample in samples where !rebased || base + sample.offset >= lower {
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
                append(base, total - keys.reduce(0) { $0 + (minutes[$1]?.amount(directory, byPath: byPath) ?? 0) })
            }
            for key in keys where key * 60 >= lower / 60 * 60 {
                let delta = minutes[key]?.amount(directory, byPath: byPath) ?? 0
                if key * 60 + 60 <= secondStart { append(key * 60, delta); continue }
                let recent = seconds.keys.filter { $0 / 60 == key && $0 >= secondStart }.sorted()
                if key * 60 < secondStart {
                    append(key * 60, delta - recent.reduce(0) { $0 + (seconds[$1]?.amount(directory, byPath: byPath) ?? 0) })
                }
                for time in recent { append(time, seconds[time]?.amount(directory, byPath: byPath) ?? 0) }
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

    /// Admission hint only. Inspect stored counts and compressed-segment
    /// estimates, never decode a bucket or wait for a writer on the UI thread.
    /// Include later hours because a point-in-time read can roll them back.
    package func historyWork(since start: Date) -> WorkBudget.Work {
        guard lock.try() else { return .history }
        defer { lock.unlock() }
        let first = (start.timeIntervalSince1970 / 3600).rounded(.down)
        var remaining = 8 * 1024 * 1024
        for (hour, bucket) in hours where Double(hour) >= first {
            remaining -= bucket.cold?.cost ?? bucket.paths.count * 192
            if remaining < 0 { return .history }
        }
        return .smallHistory
    }

    package func timelineRead(now: Date) -> TimelineRead {
        let last = Int(now.timeIntervalSince1970)
        let (snapshot, pendingGap) = lock.withLock {
            (TimelineRead(root: root, now: now, hours: hours, minutes: minutes, seconds: seconds,
                         edges: boundaries.closed, invalidated: boundaries.invalidatedHours,
                         gaps: gaps, verifiedReplayTail: verifiedReplayTail, unavailable: unavailable,
                         issues: currentIssues, issuesSince: issuesSince, earliest: trendHistoryStart(atHour: last / 3600),
                         secondStart: hasShortHistory ? max(last - 59, Int(started.timeIntervalSince1970.rounded(.up))) : last + 1), uncertainRecoveryStart)
        }
        var read = snapshot
        read.gaps = Self.visibleGaps(snapshot.gaps, pendingGap, through: now)
        return read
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
        fileprivate(set) var gaps: [MonitoringGap]
        let verifiedReplayTail: Date?
        let unavailable: [Int: Set<String>]
        let issues: Set<String>
        let issuesSince: Int?
        let earliest: Date
        let secondStart: Int

        package func history(from: Date, through: Date?, byPath: Bool = false) -> TimelineHistory {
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
                    // Each cold table is projected only while visiting that
                    // bucket, never expanded into a week of path dictionaries.
                    buckets.append(bucket)
                    // Never trust an edge bucket that can include unrelated
                    // replay. The live tail proof applies only to its right edge.
                    if replayWindows.contains(where: { window in
                        Double(start) >= window.lowerBound && Double(start) < window.upperBound &&
                            (Double(end) <= window.upperBound || verifiedReplayTail?.timeIntervalSince1970 == window.upperBound)
                    }) {
                        bridgedReplayBuckets.insert(ObjectIdentifier(bucket.version))
                    }
                }
            }
            for hour in (lower / 3600)...((upper - 1) / 3600) {
                if Task.isCancelled { return empty }
                let start = hour * 3600, end = start + 3600
                let containsVerifiedReplay = replayWindows.contains { Double(start) < $0.upperBound && Double(end) > $0.lowerBound }
                if start >= lower && (end <= upper || isPoint) &&
                    !(containsVerifiedReplay && (edges[hour] != nil || start / 60 >= recentMinute) && !hasCoarseOnlyTotals(hour)) {
                    if let whole = hours[hour], whole.limited, invalidated.contains(hour) {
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
            let coverageOfNet = gaps.netCoverage(from: startDate, through: endDate, requestedFrom: from)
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
                                   gap: coverageOfNet.missing || missingSlice, unavailable: coverage, root: root,
                                   pointResolution: pointResolution, opaqueBuckets: opaqueBuckets,
                                   coverageSummarized: coverageSummarized,
                                   rollbackInterrupted: isPoint ? coverageOfNet.missing || missingSlice : nil,
                                   replayed: coverageOfNet.replayed,
                                   bridgedReplayBuckets: bridgedReplayBuckets, byPath: byPath)
        }
    }

    // Keep one aggregate plus its closed prefix. Only the newest bucket
    // normally changes. Compare the exact selected buckets so expiration,
    // compaction, restore and out-of-order writes cannot reuse stale totals.
    private struct WindowCache {
        let byPath: Bool
        let versions: [ActivityBucket.Version]
        let projection: RapidProjection?
        let prefix: DirectoryActivityWindow
        let full: DirectoryActivityWindow
    }
    private let windowCache = QueryResultCache.Slot<WindowCache>()

    private struct LiveKey: Equatable {
        let directory: String
        let from: Date
        let minute: Int
        let revision: UInt64
        let interval: TimeInterval
        let byPath: Bool
    }
    private var liveCache: (key: LiveKey, trend: ActivityTrend)?

    // A projected window only covers the requested scope and minimum.
    // Never use it for a drill-down or after lowering the threshold.
    private func projectedWindow(_ raw: [ActivityBucket], directory: String, byPath: Bool, minimum: UInt64) -> DirectoryActivityWindow {
        let versions = raw.map(\.version)
        let cache = windowCache.value
        var plan = RapidProjection(directory, minimum: minimum, count: raw.count)
        var prepared: DirectoryActivityWindow?
        if let cache, let previous = cache.projection,
           cache.byPath == byPath, previous.minimum == minimum, previous.directory == directory,
           cache.versions.count == versions.count,
           cache.versions.dropLast().elementsEqual(versions.dropLast(), by: { $0 === $1 }) {
            if cache.versions.last === versions.last { return cache.full }
            if let latest = raw.last { plan.consider(latest, byPath: byPath) }
            // A newly important branch needs the old, small contributions
            // from every closed bucket too. Rebuild if it was not covered.
            if plan.parents.isSubset(of: previous.parents) {
                plan = previous
                prepared = cache.prefix
            }
        }
        var prefix = prepared ?? DirectoryActivityWindow(directory: directory)
        if prepared == nil {
            for bucket in raw {
                if Task.isCancelled { return prefix }
                plan.consider(bucket, byPath: byPath)
            }
            prefix.project(raw.dropLast(), plan, byPath: byPath)
            if minimum > 1, prefix.pathCount > 16_384 {
                prefix = prefix.narrowed(latest: raw.last, byPath: byPath, minimum: minimum, selection: &plan)
            }
        }
        // If the closed prefix will not be kept, append in place rather
        // than copying both dictionaries just to discard them afterwards.
        guard !Task.isCancelled, windowCache.limit > 0, let prefixCost = prefix.cacheCost,
              prefixCost <= windowCache.limit else {
            if !Task.isCancelled { prefix.project(raw.suffix(1), plan, byPath: byPath) }
            return prefix
        }
        var full = prefix
        full.project(raw.suffix(1), plan, byPath: byPath)
        if !Task.isCancelled, let fullCost = full.cacheCost {
            let cost = prefixCost + fullCost + versions.count * 64 + plan.parents.reduce(0) { $0 + $1.utf8.count + 64 }
            windowCache.store(WindowCache(byPath: byPath, versions: versions, projection: plan, prefix: prefix, full: full),
                              cost: cost)
        }
        return full
    }

    /// The net is exact. Pass the smallest threshold which will be used to
    /// resolve rows from this window. The default supports every threshold.
    package func directoryWindow(directory: String, interval: TimeInterval, now: Date, byPath: Bool = false,
                                 minimum: UInt64 = 0) -> DirectoryActivityWindow {
        let raw = directoryBuckets(interval: interval, now: now, splitEdge: true)
        let pathCount = raw.reduce(0) { count, bucket in
            if let cold = bucket.cold { return count + cold.nodeCount }
            let corrections = byPath ? bucket.sources[ActivityBucket.duplicateAllocationKey]?.count ?? 0 : 0
            return count + bucket.paths.count + corrections
        }
        if pathCount > 65_536 {
            return projectedWindow(raw, directory: directory, byPath: byPath, minimum: minimum)
        }
        let buckets = byPath ? raw.map(\.byPath) : raw
        let versions = buckets.map(\.version)
        let cached = windowCache.value
        var prefix = DirectoryActivityWindow(directory: directory)
        if let cached, cached.projection == nil, cached.byPath == byPath, PathRules.contains(directory, under: cached.full.directory),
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
            if full.pathCount <= 65_536, windowCache.limit > 0, let first = prefix.cacheCost, let last = full.cacheCost {
                windowCache.store(WindowCache(byPath: byPath, versions: versions, projection: nil, prefix: prefix, full: full),
                                  cost: first + last + versions.count * 64)
            } else {
                windowCache.clear()
            }
        }
        full.directory = directory
        return full
    }

    /// `root` names a part of the index to use for the root amounts. The change of the session is only known for the whole.
    public func report(directory: String, interval: TimeInterval, summaryOnly: Bool = false, now: Date = Date(), includeTrend: Bool = true,
                       byPath: Bool = false, root: String? = nil) -> ActivityReport {
        readReport(directory: directory, interval: interval, summaryOnly: summaryOnly, now: now, includeTrend: includeTrend,
                   byPath: byPath, root: root)
    }

    // Work on a snapshot outside the activity lock:
    // different readers can request different intervals at the same time.
    private static func reportHours(_ hours: [Int: ActivityBucket], boundaries: ActivityBoundaries, interval: TimeInterval,
                                    now: Date, directory: String? = nil) -> ([Int: ActivityBucket], Bool, [ActivityBucket]?) {
        guard interval > 3600, interval <= 86400 else { return (hours, false, nil) }
        let minute = (Int(now.timeIntervalSince1970) - Int(interval)) / 60
        guard minute % 60 != 0, let whole = hours[minute / 60] else { return (hours, true, nil) }
        var selected = hours
        if let directory, let slices = boundaries.slices(from: minute) {
            selected[minute / 60] = boundaries.trendSuffix(slices, from: minute, whole: whole, directory: directory)
            return (selected, true, slices)
        }
        guard let edge = boundaries.suffix(from: minute, whole: whole) else { return (hours, false, nil) }
        selected[minute / 60] = edge
        return (selected, true, nil)
    }

    // Both change views need the exact report window, without materializing
    // the immediate-child summary, trend, rates or coverage for each query.
    func directoryBuckets(interval: TimeInterval, now: Date, byPath: Bool = false) -> [ActivityBucket] {
        let buckets = directoryBuckets(interval: interval, now: now, splitEdge: false)
        return byPath ? buckets.map(\.byPath) : buckets
    }

    private func directoryBuckets(interval: TimeInterval, now: Date, splitEdge: Bool) -> [ActivityBucket] {
        let second = Int(now.timeIntervalSince1970)
        let cutoff = second - Int(interval)
        switch interval {
        case ...60:
            let values = lock.withLock { seconds }
            return Self.buckets(values, from: cutoff + 1, through: second)
        case ...3600:
            let values = lock.withLock { minutes }
            return Self.buckets(values, from: cutoff / 60, through: second / 60)
        default:
            let (values, edges) = lock.withLock { (hours, boundaries) }
            let minute = cutoff / 60
            if splitEdge, interval <= 86400, minute % 60 != 0, values[minute / 60] != nil,
               let slices = edges.slices(from: minute) {
                return slices + Self.buckets(values, from: minute / 60 + 1, through: second / 3600)
            }
            let (aligned, _, _) = Self.reportHours(values, boundaries: edges, interval: interval, now: now)
            return Self.buckets(aligned, from: cutoff / 3_600, through: second / 3_600)
        }
    }

    private static func buckets(_ source: [Int: ActivityBucket], from first: Int, through last: Int) -> [ActivityBucket] {
        source.keys.filter { $0 >= first && $0 <= last }.sorted().compactMap { source[$0] }
    }

    func readReport(directory: String, interval: TimeInterval, summaryOnly: Bool, now: Date, includeTrend: Bool, byPath: Bool = false,
                            root part: String? = nil, includeBucket: ((ActivityBucket) -> Void)? = nil) -> ActivityReport {
        let (rawSeconds, minutes, archivedHours, edges, sessionBytes, rawGaps, pendingGap, unavailable, currentIssues,
             started, began, hasShortHistory, retentionDays, revision, cached) =
            lock.withLock { (self.seconds, self.minutes, self.hours, self.boundaries,
                             self.sessionBytes, self.gaps, self.uncertainRecoveryStart, self.unavailable,
                             self.currentIssues, self.started, self.began, self.hasShortHistory, self.retentionDays, self.revision, self.liveCache) }
        let gaps = Self.visibleGaps(rawGaps, pendingGap, through: now)
        // Decoding a rolling edge can touch 60 minute segments. Do that
        // on the reader's snapshot, outside the event ingestion lock.
        let (hours, aligned, leadingMinutes) = Self.reportHours(archivedHours, boundaries: edges,
            interval: summaryOnly ? 0 : interval, now: now, directory: includeBucket == nil ? directory : nil)
        let seconds = byPath ? rawSeconds.mapValues(\.byPath) : rawSeconds
        var result = ActivityReport()
        if byPath { result.byPath = true }
        let second = Int(now.timeIntervalSince1970)
        var recent: Int64 = 0, directoryRecent: Int64 = 0
        for (key, b) in seconds where key > second - 60 && key <= second {
            recent += (b.amount(part ?? root) ?? 0) - b.correction(part ?? root)
            directoryRecent += (b.amount(directory) ?? 0) - b.correction(directory)
        }
        let observedSeconds = max(1, min(60, now.timeIntervalSince(started)))
        // A replay can restore a net total but not when each change happened.
        // Also check summary-only reports used while the window is closed.
        let rateStart = now - 60
        if hasShortHistory, started <= rateStart, began <= rateStart, pendingGap == nil,
           !gaps.contains(where: { $0.start < now && max($0.end, $0.replayVerifiedAt ?? $0.end) > rateStart }) {
            result.rateWindowStart = rateStart
        }
        result.rootRate = Double(recent) / observedSeconds
        result.directoryRate = Double(directoryRecent) / observedSeconds
        result.rootSession = part == nil || part == root ? sessionBytes : 0
        if summaryOnly { return result }
        result.complete = now.timeIntervalSince(started) >= interval
        var foldedHere = false
        var knownDirectories = Set<String>()
        func include(_ stored: ActivityBucket) {
            let reading = stored.reading(directory, byPath: byPath)
            foldedHere = foldedHere || reading.folded
            includeBucket?(byPath ? stored.byPath : stored)
            result.net += reading.amount ?? 0
            for (source, bytes) in reading.sources {
                result.sources[source, default: 0] += bytes
                if ActivityBucket.isCorrection(source) { result.correction += bytes }
            }
            result.limited = result.limited || stored.limited
            for child in reading.children {
                if child.directory { knownDirectories.insert(child.path) }
                result.children[child.path, default: 0] += child.amount
            }
        }
        let hour = second / 3600
        let cutoff = second - Int(interval)
        let firstHour = cutoff / 3600
        result.from = Date(timeIntervalSince1970: Double(cutoff))
        result.incompleteCoverage = currentIssues.contains { PathRules.contains($0, under: directory) || PathRules.contains(directory, under: $0) }
        if !result.incompleteCoverage {
            result.incompleteCoverage = unavailable.contains { key, paths in key >= firstHour && key <= hour &&
                paths.contains { PathRules.contains($0, under: directory) || PathRules.contains(directory, under: $0) }
            }
        }
        switch interval {
        case ...60:
            Self.buckets(rawSeconds, from: cutoff + 1, through: second).forEach(include)
        case ...3600:
            result.resolution = 60
            result.from = Date(timeIntervalSince1970: Double(cutoff / 60 * 60))
            Self.buckets(minutes, from: cutoff / 60, through: second / 60).forEach(include)
        default:
            result.resolution = 3600
            let start = aligned ? cutoff / 60 * 60 : firstHour * 3600
            result.from = Date(timeIntervalSince1970: Double(start))
            result.complete = Int(began.timeIntervalSince1970) <= cutoff && interval <= Double(retentionDays * 86400)
            if !aligned && interval <= 86400 { result.limited = true }
            leadingMinutes?.forEach(include)
            let firstWhole = leadingMinutes == nil ? firstHour : firstHour + 1
            Self.buckets(hours, from: firstWhole, through: hour).forEach(include)
        }
        // A file name can be present on only one side of a compacted
        // move or deletion. Keep the owner balance and intact subdirectories.
        if foldedHere {
            result.children = result.children.filter { knownDirectories.contains($0.key) }
            result.limited = true
        }
        result.from = max(result.from, began)
        let coverageOfNet = gaps.netCoverage(from: result.from, through: now,
                                             requestedFrom: Date(timeIntervalSince1970: Double(cutoff)))
        result.gap = coverageOfNet.missing
        if coverageOfNet.replayed {
            // Minutes survive a normal restart. Second buckets do not.
            // Coverage, retention and compaction limits still apply below.
            if interval <= 60 && !result.complete {
                result.gap = true
            } else {
                result.replayed = true
                if interval > 60, interval <= 3600, began.timeIntervalSince1970 <= Double(cutoff),
                   (firstHour...hour).allSatisfy({ !edges.invalidatedHours.contains($0) && archivedHours[$0]?.limited != true }) {
                    result.complete = true
                }
            }
        }
        if includeTrend {
            let from = result.from
            let short = interval <= 60
            let key = LiveKey(directory: directory, from: from, minute: second / 60, revision: revision, interval: interval, byPath: byPath)
            if !short, let cached, cached.key == key, cached.trend.through <= now {
                result.trend = cached.trend
            } else if short {
                var level: Int64 = 0
                let points = seconds.keys.sorted().compactMap { key -> ActivityTrendPoint? in
                    guard key > cutoff, key <= second,
                          let delta = seconds[key]?.amount(directory), delta != 0 else { return nil }
                    level += delta
                    return ActivityTrendPoint(date: Date(timeIntervalSince1970: Double(key)), deltaBytes: delta, netBytes: level)
                }
                if !points.isEmpty {
                    result.trend = ActivityTrend(from: from, through: max(from, Date(timeIntervalSince1970: Double(second))),
                                                 resolution: 1, points: points, gaps: [])
                }
            } else {
                let history = Self.timeline(directory, hours: hours, minutes: minutes, seconds: rawSeconds, gaps: gaps,
                                            earliest: from, started: started, now: now, byPath: byPath)
                let points = history.points
                if let last = points.last {
                    let end = max(last.date, from, Date(timeIntervalSince1970: Double(second / 60 * 60)))
                    result.trend = ActivityTrend(from: from, through: end, resolution: result.resolution,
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
