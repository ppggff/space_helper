import Foundation

package struct AnalysisOptions: Codable, Equatable, Sendable {
    package enum Direction: String, Codable, Sendable { case all, growth, shrinkage }
    package var direction: Direction
    package var toggled: Set<String>
    package var limit: Int
    package var reuse = false

    package init(direction: Direction = .all, toggled: Set<String> = [], limit: Int = 600) {
        self.direction = direction
        self.toggled = toggled
        self.limit = limit
    }
}

package struct DirectoryAnalysis: Codable, Equatable, Sendable {
    package enum Kind: String, Codable, Sendable {
        case folder, files, otherGrowth, otherShrinkage, unknown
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
}

private struct AnalysisBranch: Sendable {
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
/// or index is held alive by the cache. Background refreshes always read anew.
package final class AnalysisCache: @unchecked Sendable {
    private let lock = NSLock()
    private weak var history: SpaceActivity?
    private var token = UUID()
    private var interval: TimeInterval?
    private var blocked = Set<String>()
    private var tree: AnalysisBranch?
    package init() {}

    fileprivate func read(_ activity: SpaceActivity, directory: String, interval: TimeInterval?,
                          blocked: Set<String>) -> AnalysisBranch? {
        lock.withLock {
            guard history === activity, self.interval == interval, self.blocked == blocked,
                  tree?.path == directory else { return nil }
            return tree
        }
    }

    fileprivate func save(_ root: AnalysisBranch, history: SpaceActivity, interval: TimeInterval?,
                          blocked: Set<String>) {
        let id = UUID()
        lock.withLock {
            token = id
            self.history = history
            self.interval = interval
            self.blocked = blocked
            tree = root
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                if self.token == id { self.tree = nil; self.blocked = [] }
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
                          cache: AnalysisCache? = nil, reuse: Bool = false) throws -> DirectoryAnalysis {
        let root: AnalysisBranch
        if reuse, let hit = cache?.read(self, directory: directory, interval: interval, blocked: blocked) {
            root = hit
        } else {
            root = try analysisTree(directory: directory, interval: interval, now: now, blocked: blocked)
            try Task.checkCancellation()
            cache?.save(root, history: self, interval: interval, blocked: blocked)
        }
        var outline = AnalysisOutline(minimum: minimum, options: options)
        try outline.list(root.children, parent: directory, level: 0, direction: options.direction, groupSmall: true)
        return DirectoryAnalysis(growth: root.up, shrinkage: root.down, unknown: root.unknown, net: root.amount(.all),
                                 rows: outline.rows, truncated: outline.truncated)
    }

    private func analysisTree(directory: String, interval: TimeInterval?, now: Date,
                              blocked: Set<String>) throws -> AnalysisBranch {
        var buckets = [ActivityBucket]()
        let report = readReport(directory: directory, interval: interval, summaryOnly: false,
                                now: now, includeTrend: false) { buckets.append($0) }
        var totals = [String: Int64]()
        var children = [String: [String]]()
        var folders = Set<String>()
        var folded = Set<String>()
        let hidden = blocked.contains { PathRules.contains(directory, under: $0) }
        for bucket in buckets where !hidden {
            var stack = [directory]
            while let parent = stack.popLast() {
                try Task.checkCancellation()
                if bucket.folded.contains(parent) { folded.insert(parent) }
                if blocked.contains(parent) { continue }
                for path in bucket.children(of: parent) {
                    if totals[path] == nil { children[parent, default: []].append(path) }
                    totals[path, default: 0] += bucket.paths[path] ?? 0
                    if bucket.owners.contains(path) || !bucket.children(of: path).isEmpty {
                        folders.insert(path)
                        stack.append(path)
                    }
                }
            }
        }
        totals[directory] = report.net

        // Iterative postorder also handles very deep chains whose parent
        // balances are all zero. An incomplete set of files is never summed.
        var stack = [(directory, false)]
        var branches = [String: AnalysisBranch]()
        while let (key, visited) = stack.popLast() {
            try Task.checkCancellation()
            let items = children[key] ?? []
            if !visited {
                stack.append((key, true))
                for child in items where folders.contains(child) { stack.append((child, false)) }
                continue
            }
            var branch = AnalysisBranch(path: key)
            var positive: Int64 = 0, negative: Int64 = 0
            for path in items {
                if let child = branches.removeValue(forKey: path) {
                    if child.peak > 0 || child.hasUnknown { branch.append(child) }
                } else if !folded.contains(key) {
                    let bytes = totals[path] ?? 0
                    positive += max(0, bytes)
                    negative += min(0, bytes)
                }
            }
            for value in [positive, negative] where value != 0 {
                branch.append(AnalysisBranch(path: key, kind: .files, up: max(0, value),
                                             down: min(0, value), peak: value.magnitude))
            }
            let net = totals[key] ?? 0
            let residual = net - branch.amount(.all)
            if residual != 0 {
                branch.append(AnalysisBranch(path: key, kind: .unknown, unknown: residual, hasUnknown: true))
            }
            branch.peak = max(branch.peak, net.magnitude)
            branches[key] = branch
        }
        return branches[directory]!
    }
}

private struct AnalysisOutline {
    typealias Direction = AnalysisOptions.Direction
    let minimum: UInt64
    let options: AnalysisOptions
    var rows = [DirectoryAnalysis.Row]()
    var truncated = false

    mutating func list(_ children: [AnalysisBranch], parent: String, level: Int,
                       direction: Direction, groupSmall: Bool) throws {
        try Task.checkCancellation()
        var visible = [AnalysisBranch]()
        var unknown: Int64 = 0
        var up = AnalysisBranch(path: parent, kind: .otherGrowth)
        var down = AnalysisBranch(path: parent, kind: .otherShrinkage)
        for child in children {
            if direction != .all && child.amount(direction) == 0 { continue }
            if child.kind == .unknown {
                unknown += child.unknown
            } else if groupSmall && child.peak < minimum {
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
        if unknown != 0 {
            visible.append(AnalysisBranch(path: parent, kind: .unknown, unknown: unknown, hasUnknown: true))
        }
        for item in visible {
            if rows.count >= options.limit { truncated = true; return }
            let group = item.kind == .otherGrowth || item.kind == .otherShrinkage
            let side: Direction = group ? (item.kind == .otherGrowth ? .growth : .shrinkage) : direction
            let amount = item.amount(side)
            let sign = item.kind == .files && amount < 0 ? "-" : ""
            let id = item.kind.rawValue + sign + ":" + side.rawValue + ":" + item.path
            let leaf = item.children.isEmpty || (item.children.count == 1 && item.children[0].kind == .files && !group)
            let open = (!group && groupSmall && level < 10) != options.toggled.contains(id)
            rows.append(.init(id: id, path: item.path, kind: item.kind, level: level,
                              delta: amount, expanded: leaf ? nil : open))
            if !leaf && open {
                try list(item.children, parent: item.path, level: level + 1, direction: side, groupSmall: !group)
                if truncated { return }
            }
        }
    }
}
