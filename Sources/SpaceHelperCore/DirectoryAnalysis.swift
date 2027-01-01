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
        /// Present-day rows only. Historical reconstruction keeps its own
        /// path-based estimate and older service replies can omit this field.
        package var estimatedAllocation: Int64? = nil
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
    var historyID: HistoricalChangeTree.ID = -1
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

/// Retain one outline briefly for interactive regrouping. Refreshes can
/// reuse an outline when the exact selected versions are still current.
package final class AnalysisCache: @unchecked Sendable {
    private struct Version {
        // A hot bucket uses uniqueness to decide when it needs a new version.
        // Once prepared it always detaches on write, so its compressed segment
        // need not stay alive on behalf of the outline.
        private let hot: ActivityBucket.Version?
        private weak var prepared: ActivityBucket.Version?

        init(_ version: ActivityBucket.Version) {
            if version.segment == nil { hot = version }
            else { hot = nil; prepared = version }
        }

        var value: ActivityBucket.Version? { hot ?? prepared }
    }

    private struct Outline {
        weak var history: SpaceActivity?
        let interval: TimeInterval
        let byPath: Bool
        let blocked: Set<String>
        let versions: [Version]
        let tree: HistoricalChangeTree
    }
    private let slot = QueryResultCache.Slot<Outline>()
    package init() {}

    fileprivate func read(_ activity: SpaceActivity, directory: String, interval: TimeInterval,
                          byPath: Bool, blocked: Set<String>,
                          versions: [ActivityBucket.Version]? = nil) -> HistoricalChangeTree? {
        guard let entry = slot.value, entry.history === activity, entry.interval == interval, entry.byPath == byPath,
              entry.blocked == blocked, entry.tree.directory == directory else { return nil }
        if let versions, !entry.versions.elementsEqual(versions, by: { $0.value === $1 }) { return nil }
        return entry.tree
    }

    fileprivate func save(_ root: HistoricalChangeTree, history: SpaceActivity, interval: TimeInterval,
                          byPath: Bool, blocked: Set<String>, versions: [ActivityBucket.Version]) {
        let outline = Outline(history: history, interval: interval, byPath: byPath, blocked: blocked,
                              versions: versions.map(Version.init), tree: root)
        let cost = root.estimatedBytes + versions.count * 64 + blocked.reduce(0) { $0 + $1.utf8.count + 64 }
        guard let token = slot.store(outline, cost: cost) else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 30) { [weak slot] in
            slot?.clear(ifCurrent: token)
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
    package func analysis(directory: String, interval: TimeInterval, now: Date, minimum: UInt64,
                          options: AnalysisOptions, blocked: Set<String> = [],
                          cache: AnalysisCache? = nil, reuse: Bool = false,
                          range: ClosedRange<Date>? = nil, byPath: Bool = false) throws -> DirectoryAnalysis {
        if let range {
            return try timelineRead(now: now).history(from: range.lowerBound, through: range.upperBound, byPath: byPath)
                .analysisSnapshot(directory: directory, blocked: blocked).analysis(minimum: minimum, options: options)
        }
        let tree: HistoricalChangeTree
        if reuse, let hit = cache?.read(self, directory: directory, interval: interval, byPath: byPath, blocked: blocked) {
            tree = hit
        } else {
            let buckets = directoryBuckets(interval: interval, now: now)
            let versions = cache == nil ? [] : buckets.map(\.version)
            if let hit = cache?.read(self, directory: directory, interval: interval, byPath: byPath, blocked: blocked,
                                     versions: versions) {
                tree = hit
            } else {
                tree = try HistoricalChangeTree(directory: directory, root: root, buckets: buckets,
                                                byPath: byPath, blocked: blocked)
                try Task.checkCancellation()
                cache?.save(tree, history: self, interval: interval, byPath: byPath, blocked: blocked, versions: versions)
            }
        }
        return try renderAnalysis(tree, minimum: minimum, options: options, coverage: nil)
    }
}

extension TimelineHistory {
    package func analysisSnapshot(directory: String, blocked: Set<String> = []) throws -> HistoricalAnalysisSnapshot {
        let tree = try HistoricalChangeTree(directory: directory, history: self, blocked: unavailable.union(blocked))
        return HistoricalAnalysisSnapshot(tree: tree, coverage: coverage(for: directory))
    }
}

package struct HistoricalAnalysisSnapshot: Sendable {
    let tree: HistoricalChangeTree
    let coverage: TimelineCoverage

    package var estimatedBytes: Int { tree.estimatedBytes }

    package var summary: TimelineDirectoryChange {
        var children = [String: Int64]()
        var directories = Set<String>()
        var unknown = Set<String>()
        tree.forEachChild(of: 0) { id, child in
            let path = tree.path(id, under: tree.directory)
            children[path] = child.net
            if child.directory { directories.insert(path) }
            if child.flags.contains(.hasUnknown) { unknown.insert(path) }
        }
        return TimelineDirectoryChange(coverage: coverage, net: tree[0].net, children: children,
                                       unknownChildren: unknown, directories: directories)
    }

    package func analysis(minimum: UInt64, options: AnalysisOptions) throws -> DirectoryAnalysis {
        try renderAnalysis(tree, minimum: minimum, options: options, coverage: coverage)
    }
}

private extension AnalysisOptions.Direction {
    func includes(up: Int64, down: Int64, peak: UInt64, minimum: UInt64) -> Bool {
        switch self {
        case .all: peak >= minimum
        case .growth: up != 0 && up.magnitude >= minimum
        case .shrinkage: down != 0 && down.magnitude >= minimum
        }
    }
}

private extension HistoricalChangeTree {
    func branch(_ id: ID, path: String) -> AnalysisBranch {
        let row = self[id]
        let kind: DirectoryAnalysis.Kind = row.flags.contains(.groupedFiles) ? .files : (row.directory ? .folder : .file)
        return AnalysisBranch(path: path, kind: kind, historyID: id,
                              up: row.up, down: row.down, unknown: row.unknown,
                              hasUnknown: row.flags.contains(.hasUnknown), peak: row.peak)
    }

    func children(of parent: AnalysisBranch, direction: AnalysisOptions.Direction,
                  minimum: UInt64?) throws -> [AnalysisBranch] {
        var list = [AnalysisBranch](), net: Int64 = 0
        var visited = 0
        try forEachChild(of: parent.historyID) { id, row in
            visited += 1
            if visited.isMultiple(of: 1024) { try Task.checkCancellation() }
            // Include every amount in the residual, but build a path only
            // for rows that the selected filter can show.
            net += row.net
            if let minimum, !direction.includes(up: row.up, down: row.down, peak: row.peak, minimum: minimum) { return }
            let childPath = row.flags.contains(.groupedFiles) ? parent.path : path(id, under: parent.path)
            list.append(branch(id, path: childPath))
        }
        let row = self[parent.historyID]
        if row.flags.contains(.ownUnknown) {
            list.append(AnalysisBranch(path: parent.path, kind: .unknown, unknown: row.net - net, hasUnknown: true))
        }
        return list
    }
}

private func renderAnalysis(_ history: HistoricalChangeTree, minimum: UInt64, options: AnalysisOptions,
                            coverage: TimelineCoverage?) throws -> DirectoryAnalysis {
    let root = history.branch(0, path: history.directory)
    let children = try history.children(of: root, direction: options.direction,
                                        minimum: options.meetsMinimumOnly == true ? minimum : nil)

    func layout(_ depth: Int, _ settings: AnalysisOptions) throws -> AnalysisOutline {
        var result = AnalysisOutline(minimum: minimum, options: settings, depth: depth, history: history)
        try result.list(children, parent: root.path, level: 0,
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

private struct AnalysisOutline {
    typealias Direction = AnalysisOptions.Direction
    let minimum: UInt64
    let options: AnalysisOptions
    let depth: Int
    let history: HistoricalChangeTree
    var rows = [DirectoryAnalysis.Row]()
    var truncated = false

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
            if options.meetsMinimumOnly == true &&
                !direction.includes(up: child.up, down: child.down, peak: child.peak, minimum: minimum) { continue }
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
            let leaf: Bool
            if item.historyID >= 0 {
                let row = history[item.historyID]
                if row.first >= 0, !row.flags.contains(.ownUnknown),
                   history[row.first].flags.contains(.groupedFiles), history[row.first].next < 0 {
                    // A single group merely repeats the folder's value.
                    leaf = true
                } else if options.meetsMinimumOnly == true {
                    var found = row.flags.contains(.ownUnknown) && side == .all && minimum == 0
                    var id = row.first
                    while id >= 0 && !found {
                        let child = history[id]
                        found = side.includes(up: child.up, down: child.down, peak: child.peak, minimum: minimum)
                        id = child.next
                    }
                    leaf = !found
                } else {
                    leaf = row.first < 0 && !row.flags.contains(.ownUnknown)
                }
            } else {
                leaf = item.children.isEmpty
            }
            let open = (!group && groupSmall && level < depth) != options.toggled.contains(id)
            rows.append(.init(id: id, path: item.path, kind: item.kind, level: level,
                              delta: amount, expanded: leaf ? nil : open))
            if !leaf && open {
                let nested: [AnalysisBranch]
                if item.historyID >= 0 {
                    nested = try history.children(of: item, direction: side,
                                                 minimum: options.meetsMinimumOnly == true ? minimum : nil)
                } else {
                    nested = item.children
                }
                try list(nested, parent: item.path, level: level + 1, direction: side, groupSmall: !group)
                if truncated { return }
            }
        }
    }
}

extension HistoricalAnalysisSnapshot {
    package var deepFolders: Set<String> {
        var paths = Set<String>()
        var stack = [(HistoricalChangeTree.ID(0), tree.directory)]
        while let (id, path) = stack.popLast() {
            if Task.isCancelled { break }
            tree.forEachChild(of: id) { child, row in
                guard row.directory else { return }
                let name = tree.path(child, under: path)
                if id != 0 { paths.insert(name) }
                stack.append((child, name))
            }
        }
        return paths
    }

    package struct RapidRow: Codable, Sendable, Equatable {
        package let delta: Int64
        package let bytes: Int64?
        package let remainder: Bool

        package init(delta: Int64, bytes: Int64?, remainder: Bool) {
            self.delta = delta
            self.bytes = bytes
            self.remainder = remainder
        }
    }

    package func rapid(minimum: UInt64, smart: Bool, maxDepth: Int?, sizes: [String: Int64]) throws -> [String: RapidRow] {
        try rapid(minimum: minimum, smart: smart, maxDepth: maxDepth) { _ in sizes }
    }

    package func rapid(minimum: UInt64, smart: Bool, maxDepth: Int?, sizes: HistoricalSizes) throws -> [String: RapidRow] {
        try rapid(minimum: minimum, smart: smart, maxDepth: maxDepth) { try sizes.resolve($0) }
    }

    private func rapid(minimum: UInt64, smart: Bool, maxDepth: Int?,
                       resolve: (Dictionary<String, DirectoryActivityWindow.Entry>.Keys) throws -> [String: Int64]) throws
        -> [String: RapidRow] {
        var entries = [String: DirectoryActivityWindow.Entry]()
        var stack = [(HistoricalChangeTree.ID(0), HistoricalChangeTree.ID(-1), tree.directory, 0, false)]
        var branches = [HistoricalChangeTree.ID: RapidBranch]()
        while let (id, parent, path, depth, visited) = stack.popLast() {
            try Task.checkCancellation()
            let node = tree[id]
            if !visited {
                stack.append((id, parent, path, depth, true))
                guard depth < (maxDepth ?? .max) else { continue }
                var branch = RapidBranch()
                try tree.forEachChild(of: id) { child, row in
                    if child.isMultiple(of: 1024) { try Task.checkCancellation() }
                    guard row.directory else { branch.files += row.net; return }
                    branch.childNet += row.net
                    if row.peak == 0 { return }
                    if row.peak < minimum {
                        // No descendant can produce a row. This folder still
                        // counts as a small sibling for smart grouping.
                        var skipped = RapidBranch()
                        skipped.finish(path: "", delta: row.net, parentDelta: node.net,
                                       minimum: minimum, smart: smart, output: &entries, up: &branch)
                    } else {
                        stack.append((child, id, tree.path(child, under: path), depth + 1, false))
                    }
                }
                branches[id] = branch
                continue
            }
            var branch = branches.removeValue(forKey: id) ?? RapidBranch()
            if depth == 0 {
                if branch.files != 0, branch.files.magnitude >= minimum {
                    entries[path] = .init(delta: branch.files, remainder: true)
                }
            } else {
                branch.finish(path: path, delta: node.net, parentDelta: tree[parent].net,
                              minimum: minimum, smart: smart, output: &entries, up: &branches[parent, default: RapidBranch()])
            }
        }
        // Exclude only the nearest separately listed subtrees, including those
        // hidden later by the direction filter. Never infer a missing size.
        let sizes = try resolve(entries.keys)
        var remaining = sizes
        remaining[tree.directory] = nil
        for path in entries.keys where path != tree.directory {
            try Task.checkCancellation()
            var cursor = PathRules.parentOfNormalizedPath(path)
            while let parent = cursor, parent != tree.directory {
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
