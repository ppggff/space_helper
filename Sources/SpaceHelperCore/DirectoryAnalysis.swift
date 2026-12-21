import Foundation

package struct AnalysisOptions: Codable, Equatable, Sendable {
    package enum Direction: String, Codable, Sendable { case all, growth, shrinkage }
    package enum Expansion: String, Codable, Sendable, CaseIterable { case automatic, top, expanded }
    package var expansion: Expansion = .automatic
    package var pinnedDepth: Int?
    package var direction: Direction
    package var toggled: Set<String>
    package var limit: Int
    package var reuse = false
    // Older clients and offline audits can still request the complete grouped breakdown.
    package var meetsMinimumOnly: Bool?

    package init(direction: Direction = .all, toggled: Set<String> = [], limit: Int = 600) {
        self.direction = direction
        self.toggled = toggled
        self.limit = limit
    }
}

package struct DirectoryAnalysis: Codable, Equatable, Sendable {
    package enum Kind: String, Codable, Sendable {
        case folder, file, files, otherGrowth, otherShrinkage, unknown
    }
    package struct Row: Identifiable, Codable, Equatable, Sendable {
        package let id: String
        package let path: String
        package let kind: Kind
        package let level: Int
        package let delta: Int64
        package let expanded: Bool?
        package var allocated: Int64?
    }
    package let growth: Int64
    package let shrinkage: Int64
    package let unknown: Int64
    package let net: Int64
    package var rows: [Row]
    package let truncated: Bool
    package let initialDepth: Int
    package var timeline: TimelineCoverage?
}

fileprivate struct AnalysisBranch: Sendable {
    let path: String
    var kind: DirectoryAnalysis.Kind = .folder
    var children = [AnalysisBranch]()
    var up: Int64 = 0
    var down: Int64 = 0
    var unknown: Int64 = 0
    var hasUnknown = false
    var peak: UInt64 = 0

    func amount(_ direction: AnalysisOptions.Direction) -> Int64 {
        switch direction {
        case .all: up + down + unknown
        case .growth: up
        case .shrinkage: down
        }
    }

    mutating func append(_ child: AnalysisBranch) {
        children.append(child)
        up += child.up
        down += child.down
        unknown += child.unknown
        hasUnknown = hasUnknown || child.hasUnknown
        peak = max(peak, child.peak)
    }
}

/// Retain one outline briefly for interactive regrouping. No history bucket
/// or index is held alive by the cache. Refreshes can reuse an outline when
/// the exact selected bucket versions are still current.
package final class AnalysisCache: @unchecked Sendable {
    private let lock = NSLock()
    private weak var history: SpaceActivity?
    private var token = UUID()
    private var interval: TimeInterval?
    private var range: ClosedRange<Date>?
    private var blocked = Set<String>()
    private var versions = [ActivityBucket.Version]()
    private var tree: AnalysisBranch?
    package init() {}

    fileprivate func read(_ activity: SpaceActivity, directory: String, interval: TimeInterval?,
                          blocked: Set<String>, range: ClosedRange<Date>? = nil,
                          versions: [ActivityBucket.Version]? = nil) -> AnalysisBranch? {
        lock.withLock {
            guard history === activity, self.interval == interval, self.range == range, self.blocked == blocked,
                  tree?.path == directory, versions.map({ $0 == self.versions }) ?? true else { return nil }
            return tree
        }
    }

    fileprivate func save(_ root: AnalysisBranch, history: SpaceActivity, interval: TimeInterval?,
                          blocked: Set<String>, range: ClosedRange<Date>?, versions: [ActivityBucket.Version]) {
        let id = UUID()
        lock.withLock {
            token = id
            self.history = history
            self.interval = interval
            self.range = range
            self.blocked = blocked
            self.versions = versions
            tree = root
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                if self.token == id {
                    self.tree = nil
                    self.blocked = []
                    self.versions = []
                }
            }
        }
    }
}

extension IndexStore {
    package func analysisBlockedPaths() -> Set<String> {
        Set(coverage.retryPaths.keys.filter { accessDenied(at: $0) })
    }
}

extension SpaceActivity {
    /// Read the same buckets as the normal table. Keep paths until they have
    /// netted across the entire window, then split by sign exactly once.
    package func analysis(directory: String, interval: TimeInterval?, now: Date, minimum: UInt64,
                          options: AnalysisOptions, blocked: Set<String> = [],
                          cache: AnalysisCache? = nil, reuse: Bool = false,
                          range: ClosedRange<Date>? = nil) throws -> DirectoryAnalysis {
        if let range {
            return try timelineHistory(from: range.lowerBound, through: range.upperBound, now: now)
                .analysisSnapshot(directory: directory, blocked: blocked).analysis(minimum: minimum, options: options)
        }
        let root: AnalysisBranch
        if reuse, let hit = cache?.read(self, directory: directory, interval: interval, blocked: blocked) {
            root = hit
        } else {
            let buckets = directoryBuckets(interval: interval, now: now)
            let versions = cache == nil ? [] : buckets.map(\.version)
            if let hit = cache?.read(self, directory: directory, interval: interval, blocked: blocked,
                                     versions: versions) {
                root = hit
            } else {
                root = try analysisTree(directory: directory, buckets: buckets, blocked: blocked, timeline: nil)
                try Task.checkCancellation()
                cache?.save(root, history: self, interval: interval, blocked: blocked, range: nil, versions: versions)
            }
        }
        return try renderAnalysis(root, minimum: minimum, options: options, coverage: nil)
    }
}

extension TimelineHistory {
    package func analysisSnapshot(directory: String, blocked: Set<String> = []) throws -> HistoricalAnalysisSnapshot {
        let tree = try analysisTree(directory: directory, buckets: buckets, blocked: unavailable.union(blocked), timeline: self)
        return HistoricalAnalysisSnapshot(root: tree, coverage: coverage(for: directory))
    }
}

package struct HistoricalAnalysisSnapshot: Sendable {
    fileprivate let root: AnalysisBranch
    let coverage: TimelineCoverage

    package var summary: TimelineDirectoryChange {
        var children = [String: Int64]()
        var directories = Set<String>()
        var unknown = Set<String>()
        for child in root.children where child.kind == .folder || child.kind == .file {
            children[child.path] = child.amount(.all)
            if child.kind == .folder { directories.insert(child.path) }
            if child.hasUnknown { unknown.insert(child.path) }
        }
        return TimelineDirectoryChange(coverage: coverage, net: root.amount(.all), children: children,
                                       unknownChildren: unknown, directories: directories)
    }

    package func analysis(minimum: UInt64, options: AnalysisOptions) throws -> DirectoryAnalysis {
        try renderAnalysis(root, minimum: minimum, options: options, coverage: coverage)
    }
}

private func renderAnalysis(_ root: AnalysisBranch, minimum: UInt64, options: AnalysisOptions,
                            coverage: TimelineCoverage?) throws -> DirectoryAnalysis {
    func layout(_ depth: Int, _ settings: AnalysisOptions) throws -> AnalysisOutline {
        var result = AnalysisOutline(minimum: minimum, options: settings, depth: depth)
        try result.list(root.children, parent: root.path, level: 0,
                        direction: settings.direction, groupSmall: true)
        return result
    }
    let depth: Int
    var initial: AnalysisOutline?
    switch options.expansion {
    case .top: depth = 0
    case .expanded: depth = 10
    case .automatic:
        // Don't cut off later siblings just because the first subtree
        // is deep. Probe without manual overrides so clicks stay local.
        if let pinned = options.pinnedDepth, [0, 2, 10].contains(pinned), !options.toggled.isEmpty {
            depth = pinned
        } else {
            var probe = options
            probe.toggled = []
            probe.limit = 60
            let full = try layout(10, probe)
            if !full.truncated {
                depth = 10
                initial = full
            } else {
                let compact = try layout(2, probe)
                depth = compact.truncated ? 0 : 2
                if !compact.truncated { initial = compact }
            }
        }
    }
    let outline: AnalysisOutline
    if let initial, options.toggled.isEmpty, initial.rows.count <= options.limit {
        outline = initial
    } else {
        outline = try layout(depth, options)
    }
    return DirectoryAnalysis(growth: root.up, shrinkage: root.down, unknown: root.unknown, net: root.amount(.all),
                             rows: outline.rows, truncated: outline.truncated, initialDepth: depth,
                             timeline: coverage)
}

private func analysisTree(directory: String, buckets: [ActivityBucket],
                          blocked: Set<String>, timeline: TimelineHistory?) throws -> AnalysisBranch {
    // A path always has the same parent across buckets. Intern it once,
    // before its children. Reverse insertion order is then a postorder
    // without a second path walk or a dictionary of completed subtrees.
    struct Node {
        let parent: Int
        var branch: AnalysisBranch
        var net: Int64 = 0
        var directory = false
        var positive: Int64 = 0
        var negative: Int64 = 0
    }
    let net = buckets.reduce(Int64(0)) { $0 + ($1.amount(directory) ?? 0) }
    var nodes = [Node(parent: -1, branch: AnalysisBranch(path: directory), net: net, directory: true)]
    var indices = [String: Int]()
    var folded = Set<String>()
    var opaque = false
    let showFiles = timeline != nil
    let hidden = blocked.contains { PathRules.contains(directory, under: $0) }
    for bucket in buckets where !hidden {
        try Task.checkCancellation()
        if let timeline, timeline.isOpaque(bucket) ||
            bucket.hasFoldedTimelineAncestor(of: directory, root: timeline.root) {
            opaque = true
            continue
        }
        func accumulate(_ path: String, parent: Int, delta: Int64, directory: Bool) -> Int {
            let id: Int
            if let existing = indices[path] {
                id = existing
            } else {
                id = nodes.count
                indices[path] = id
                nodes.append(Node(parent: parent, branch: AnalysisBranch(path: path)))
            }
            nodes[id].net += delta
            nodes[id].directory = nodes[id].directory || directory
            return id
        }
        if let cold = bucket.cold {
            let tree = cold.tree()
            tree.walk(from: directory, cancellable: true, descend: { !blocked.contains($0) }) { _, path, row in
                if row.flags & 4 != 0 { folded.insert(path) }
                guard path != directory, row.flags & 8 != 0,
                      let parent = PathRules.parentOfNormalizedPath(path) else { return }
                let hasChildren = (row.first..<(row.first + row.count)).contains { tree.nodes[$0].flags & 8 != 0 }
                _ = accumulate(path, parent: indices[parent] ?? 0, delta: row.bytes,
                               directory: hasChildren || row.flags & 2 != 0)
            }
            try Task.checkCancellation()
        } else {
            folded.formUnion(bucket.folded)
            var stack = [(0, bucket.children(of: directory))]
            var visited = 0
            while let (parent, items) = stack.popLast() {
                for path in items {
                    visited += 1
                    if visited.isMultiple(of: 1024) { try Task.checkCancellation() }
                    let descendants = bucket.children(of: path)
                    let id = accumulate(path, parent: parent, delta: bucket.paths[path] ?? 0,
                                        directory: !descendants.isEmpty || bucket.owners.contains(path))
                    if !descendants.isEmpty && !blocked.contains(path) { stack.append((id, descendants)) }
                }
            }
        }
    }

    var missingDirectories = Set<String>()
    if showFiles {
        for path in blocked where PathRules.contains(path, under: directory) {
            var ancestor = path
            while ancestor != directory && indices[ancestor].map({ !nodes[$0].directory }) != false {
                guard let parent = PathRules.parentOfNormalizedPath(ancestor) else { break }
                ancestor = parent
            }
            missingDirectories.insert(ancestor)
        }
        if hidden { missingDirectories.insert(directory) }
    }
    // Consume each file's net once, after all minutes and hours have
    // merged. Folding in any bucket invalidates all direct file details.
    while var node = nodes.popLast() {
        if nodes.count.isMultiple(of: 1024) { try Task.checkCancellation() }
        if !node.directory {
            if !opaque && !folded.contains(nodes[node.parent].branch.path) {
                if showFiles, node.net != 0 {
                    nodes[node.parent].branch.append(AnalysisBranch(path: node.branch.path, kind: .file,
                        up: max(0, node.net), down: min(0, node.net), peak: node.net.magnitude))
                } else if node.net > 0 { nodes[node.parent].positive += node.net }
                else { nodes[node.parent].negative += node.net }
            }
            continue
        }
        let key = node.branch.path
        if node.positive > 0 {
            node.branch.append(AnalysisBranch(path: key, kind: .files, up: node.positive, peak: node.positive.magnitude))
        }
        if node.negative < 0 {
            node.branch.append(AnalysisBranch(path: key, kind: .files, down: node.negative, peak: node.negative.magnitude))
        }
        let residual = node.net - node.branch.amount(.all)
        if residual != 0 || (showFiles && (folded.contains(key) || missingDirectories.contains(key) || opaque)) {
            node.branch.append(AnalysisBranch(path: key, kind: .unknown, unknown: residual, hasUnknown: true))
        }
        node.branch.peak = max(node.branch.peak, node.net.magnitude)
        if node.parent < 0 { return node.branch }
        if node.branch.peak > 0 || node.branch.hasUnknown {
            nodes[node.parent].branch.append(node.branch)
        }
    }
    preconditionFailure("Missing analysis root")
}

private struct AnalysisOutline {
    typealias Direction = AnalysisOptions.Direction
    let minimum: UInt64
    let options: AnalysisOptions
    let depth: Int
    var rows = [DirectoryAnalysis.Row]()
    var truncated = false

    private func meetsMinimum(_ branch: AnalysisBranch, direction: Direction) -> Bool {
        if direction == .all { return branch.peak >= minimum }
        let amount = branch.amount(direction)
        return amount != 0 && amount.magnitude >= minimum
    }

    mutating func list(_ children: [AnalysisBranch], parent: String, level: Int,
                       direction: Direction, groupSmall: Bool) throws {
        try Task.checkCancellation()
        var visible = [AnalysisBranch]()
        var unknown: Int64 = 0
        var hasUnknown = false
        var up = AnalysisBranch(path: parent, kind: .otherGrowth)
        var down = AnalysisBranch(path: parent, kind: .otherShrinkage)
        for child in children {
            if direction != .all && child.amount(direction) == 0 { continue }
            if options.meetsMinimumOnly == true && !meetsMinimum(child, direction: direction) { continue }
            if child.kind == .unknown {
                unknown += child.unknown
                hasUnknown = hasUnknown || child.hasUnknown
            } else if options.meetsMinimumOnly != true && groupSmall && child.peak < minimum {
                if direction == .all { unknown += child.unknown }
                if direction != .shrinkage && child.up > 0 { up.append(child) }
                if direction != .growth && child.down < 0 { down.append(child) }
            } else { visible.append(child) }
        }
        visible.sort {
            let a = max($0.peak, $0.unknown.magnitude), b = max($1.peak, $1.unknown.magnitude)
            if a != b { return a > b }
            if $0.path != $1.path { return $0.path < $1.path }
            return $0.amount(direction) > $1.amount(direction)
        }
        if !up.children.isEmpty { visible.append(up) }
        if !down.children.isEmpty { visible.append(down) }
        if unknown != 0 || hasUnknown {
            visible.append(AnalysisBranch(path: parent, kind: .unknown, unknown: unknown, hasUnknown: true))
        }
        for item in visible {
            if rows.count >= options.limit { truncated = true; return }
            let group = item.kind == .otherGrowth || item.kind == .otherShrinkage
            let side: Direction = group ? (item.kind == .otherGrowth ? .growth : .shrinkage) : direction
            let amount = item.amount(side)
            let sign = item.kind == .files && amount < 0 ? "-" : ""
            let id = item.kind.rawValue + sign + ":" + side.rawValue + ":" + item.path
            let hasVisibleChildren = options.meetsMinimumOnly != true ||
                item.children.contains { meetsMinimum($0, direction: side) }
            let leaf = !hasVisibleChildren || item.children.isEmpty ||
                (item.children.count == 1 && item.children[0].kind == .files && !group)
            let open = (!group && groupSmall && level < depth) != options.toggled.contains(id)
            rows.append(.init(id: id, path: item.path, kind: item.kind, level: level,
                              delta: amount, expanded: leaf ? nil : open))
            if !leaf && open {
                try list(item.children, parent: item.path, level: level + 1, direction: side, groupSmall: !group)
                if truncated { return }
            }
        }
    }
}

extension HistoricalAnalysisSnapshot {
    package var deepFolders: Set<String> {
        var paths = Set<String>()
        var stack = root.children.filter { $0.kind == .folder }
        while let branch = stack.popLast() {
            if Task.isCancelled { break }
            for child in branch.children where child.kind == .folder {
                paths.insert(child.path)
                stack.append(child)
            }
        }
        return paths
    }

    package struct RapidRow: Codable, Sendable, Equatable {
        package let delta: Int64
        package let bytes: Int64?
        package let remainder: Bool
    }

    package func rapid(minimum: UInt64, smart: Bool, maxDepth: Int?, sizes: [String: Int64]) throws -> [String: RapidRow] {
        var entries = [String: DirectoryActivityWindow.Entry]()
        var stack = [(root, 0, false, Int64(0))]
        var branches = [String: RapidBranch]()
        while let (node, depth, visited, parentDelta) = stack.popLast() {
            try Task.checkCancellation()
            let path = node.path
            if !visited {
                stack.append((node, depth, true, parentDelta))
                guard depth < (maxDepth ?? .max) else { continue }
                for child in node.children {
                    switch child.kind {
                    case .folder:
                        branches[path, default: RapidBranch()].childNet += child.amount(.all)
                        stack.append((child, depth + 1, false, node.amount(.all)))
                    case .file: branches[path, default: RapidBranch()].files += child.amount(.all)
                    default: break
                    }
                }
                continue
            }
            var branch = branches.removeValue(forKey: path) ?? RapidBranch()
            if depth == 0 {
                if branch.files != 0, branch.files.magnitude >= minimum {
                    entries[path] = .init(delta: branch.files, remainder: true)
                }
            } else if let parent = PathRules.parentOfNormalizedPath(path) {
                branch.finish(path: path, delta: node.amount(.all), parentDelta: parentDelta,
                              minimum: minimum, smart: smart, output: &entries, up: &branches[parent, default: RapidBranch()])
            }
        }
        // Exclude only the nearest separately listed subtrees, including those
        // hidden later by the direction filter. Never infer a missing size.
        var remaining = sizes
        remaining[root.path] = nil
        for path in entries.keys where path != root.path {
            try Task.checkCancellation()
            var cursor = PathRules.parentOfNormalizedPath(path)
            while let parent = cursor, parent != root.path {
                if entries[parent] != nil {
                    if let whole = remaining[parent], let child = sizes[path], child <= whole {
                        remaining[parent] = whole - child
                    } else { remaining[parent] = nil }
                    break
                }
                cursor = PathRules.parentOfNormalizedPath(parent)
            }
        }
        return Dictionary(uniqueKeysWithValues: entries.map { path, entry in
            (path, RapidRow(delta: entry.delta, bytes: remaining[path], remainder: entry.remainder))
        })
    }
}
