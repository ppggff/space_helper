import Foundation

/// Sums of the results of several disks. Their files never overlap, so amounts can be added.
private enum TrendSum {
    static func points(_ parts: [[ActivityTrendPoint]], in range: ClosedRange<Date>) -> [ActivityTrendPoint] {
        var deltas = [Date: (bytes: Int64, observed: Int64)]()
        for point in parts.joined() {
            // The disks are read moments apart.
            let date = min(max(point.date, range.lowerBound), range.upperBound)
            let sum = deltas[date] ?? (0, 0)
            deltas[date] = (sum.bytes + point.deltaBytes, sum.observed + point.observationDelta)
        }
        var level: Int64 = 0
        return deltas.sorted { $0.key < $1.key }.compactMap { date, delta in
            guard delta.bytes != 0 || delta.observed != 0 else { return nil }
            level += delta.bytes
            return ActivityTrendPoint(date: date, deltaBytes: delta.bytes, netBytes: level,
                                      originalDelta: delta.observed == delta.bytes ? nil : delta.observed)
        }
    }

    static func gaps(_ ranges: [Range<Date>]) -> [Range<Date>] {
        var result = [Range<Date>]()
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) where !range.isEmpty {
            if let last = result.last, range.lowerBound <= last.upperBound {
                result[result.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else { result.append(range) }
        }
        return result
    }
}

extension ActivityTrend {
    /// `from` is the start of the records of a disk. The time before it is a gap.
    package static func sum(_ parts: [(trend: ActivityTrend?, from: Date)], missingSince: Date? = nil) -> ActivityTrend? {
        let trends = parts.compactMap(\.trend)
        guard let first = parts.first?.trend ?? trends.first else { return nil }
        guard parts.count > 1 || missingSince != nil else { return first }
        let from = trends.map(\.from).min() ?? first.from
        let through = max(from, trends.map(\.through).max() ?? first.through)
        // Reads a few moments apart start at slightly different times.
        let late = parts.compactMap { $0.from > from + 60 && $0.from < through ? from..<$0.from : nil }
        var known = trends.flatMap(\.gaps).compactMap { gap -> Range<Date>? in
            let lower = max(gap.lowerBound, from), upper = min(gap.upperBound, through)
            return lower < upper ? lower..<upper : nil
        }
        if let missingSince, missingSince < through { known.append(max(from, missingSince)..<through) }
        return ActivityTrend(from: from, through: through, resolution: trends.map(\.resolution).max() ?? 1,
                             points: TrendSum.points(trends.map(\.points), in: from...through), gaps: TrendSum.gaps(late + known))
    }
}

extension ActivityTrendHistory {
    package static func sum(_ parts: [ActivityTrendHistory]) -> ActivityTrendHistory? {
        guard let first = parts.first, parts.count > 1 else { return parts.first }
        let earliest = parts.map(\.earliest).min() ?? first.earliest
        let through = parts.map(\.through).max() ?? first.through
        let unknown = parts.flatMap { part -> [Range<Date>] in
            [earliest..<max(earliest, part.earliest)] + (part.through + 60 < through ? [part.through..<through] : [])
        }
        return ActivityTrendHistory(earliest: earliest, through: through,
                                    secondsFrom: parts.map(\.secondsFrom).max() ?? first.secondsFrom,
                                    minutesFrom: parts.map(\.minutesFrom).max() ?? first.minutesFrom,
                                    points: TrendSum.points(parts.map(\.points), in: earliest...max(earliest, through)),
                                    gaps: TrendSum.gaps(parts.flatMap(\.gaps) + unknown))
    }
}

/// The disk below a folder in the results for that folder. Its page covers the whole disk.
package struct DiskPart<Page: Sendable>: Sendable {
    package let path: String
    /// Nil if the size is not known. It then does not count.
    package let bytes: Int64?
    package let page: Page

    package init(path: String, bytes: Int64?, page: Page) {
        self.path = path
        self.bytes = bytes
        self.page = page
    }
}

extension HistoricalDirectoryPage {
    /// Each disk contributes once, through the child that leads to its mount.
    package func adding(_ disks: [DiskPart<HistoricalDirectoryPage?>]) -> Self {
        guard !disks.isEmpty else { return self }
        let branches = Dictionary(grouping: disks) { PathRules.child(toward: $0.path, in: directory.path) ?? $0.path }
        var rows = Dictionary(uniqueKeysWithValues: children.map { ($0.path, $0) })
        for (path, parts) in branches {
            let local = parts.contains { $0.path == path } ? nil : rows[path]
            let sizes = parts.compactMap(\.bytes)
            let known = local?.estimatedBytes != nil || !sizes.isEmpty
            let size = known ? sizes.reduce(local?.estimatedBytes ?? 0, +) : nil
            let missing = local?.detailsMissing == true || parts.contains { $0.page?.directory.detailsMissing == true }
            rows[path] = Row(path: path, estimatedBytes: size, detailsMissing: missing)
        }
        let total = directory.estimatedBytes.map { own in disks.reduce(own) { $0 + ($1.bytes ?? 0) } }
        var result = Self(at: at, directory: Row(path: directory.path, estimatedBytes: total, detailsMissing: directory.detailsMissing),
                          children: rows.values.sorted {
            $0.estimatedBytes == $1.estimatedBytes ? $0.path < $1.path : ($0.estimatedBytes ?? -1) > ($1.estimatedBytes ?? -1)
        })
        result.analysisID = analysisID
        result.coverageSummarized = coverageSummarized == true || disks.contains { $0.page?.coverageSummarized == true } ? true : nil
        result.estimateInterrupted = estimateInterrupted
        result.change = change?.adding(branches.flatMap { path, parts in parts.map { (path, $0.page?.change) } })
        return result
    }
}

extension TimelineDirectoryChange {
    fileprivate func adding(_ disks: [(path: String, change: TimelineDirectoryChange?)]) -> Self {
        var net = net, children = children, unknown = unknownChildren, directories = directories
        var incomplete = coverage.incomplete, limited = coverage.limited
        var replayed = coverage.replayed
        for (path, change) in disks {
            guard let change, let from = change.coverage.from else {
                unknown.insert(path)
                incomplete = true
                continue
            }
            directories?.insert(path)
            net += change.net
            children[path, default: 0] += change.net
            if !change.unknownChildren.isEmpty { unknown.insert(path) }
            incomplete = incomplete || change.coverage.incomplete || coverage.from.map { from > $0 + 60 } == true
            limited = limited || change.coverage.limited
            if change.coverage.replayed == true { replayed = true }
        }
        return Self(coverage: .init(from: coverage.from, through: coverage.through, incomplete: incomplete, limited: limited, replayed: replayed),
                    net: net, children: children, unknownChildren: unknown, directories: directories)
    }
}

extension AnalysisOptions {
    /// The same number of open levels as in a page that is already there.
    package func matching(depth: Int) -> Self {
        guard expansion == .automatic else { return self }
        var result = self
        result.pinnedDepth = depth
        // Only a changed tree keeps its depth.
        result.toggled.insert("")
        return result
    }
}

extension DirectoryAnalysis {
    /// Join outlines at the real mount paths. A folder already present in the
    /// enclosing index (e.g. Volumes) is augmented, never duplicated. Preserve
    /// each outline's file groups and the user's disclosure state.
    package func adding(_ disks: [DiskPart<DirectoryAnalysis>], under directory: String,
                        minimum: UInt64, options: AnalysisOptions, sizes: [String: Int64] = [:],
                        estimates: [String: Int64] = [:]) -> Self {
        guard !disks.isEmpty else { return self }
        var growth = growth, shrinkage = shrinkage, unknown = unknown, net = net, timeline = timeline
        var truncated = truncated
        var nodes = [String: Row](), children = [String: [String]]()
        let prefix = Kind.folder.rawValue + ":" + options.direction.rawValue + ":"
        func attach(_ rows: [Row], to parent: String) {
            var stack = [parent]
            for row in rows {
                while stack.count > row.level + 1 { stack.removeLast() }
                children[stack.last ?? parent, default: []].append(row.id)
                nodes[row.id] = row
                stack.append(row.id)
            }
        }
        attach(rows, to: "")
        var branches = [String: (delta: Int64, bytes: Int64?)]()
        for disk in disks {
            let page = disk.page
            growth += page.growth
            shrinkage += page.shrinkage
            unknown += page.unknown
            net += page.net
            truncated = truncated || page.truncated
            if let own = timeline, let other = page.timeline {
                let late = own.from.flatMap { from in other.from.map { $0 > from + 60 } } ?? false
                timeline = TimelineCoverage(from: own.from, through: own.through, incomplete: own.incomplete || other.incomplete || late,
                                            limited: own.limited || other.limited,
                                            replayed: own.replayed == true || other.replayed == true ? true : nil)
            }
            let delta = switch options.direction {
            case .all: page.net
            case .growth: page.growth
            case .shrinkage: page.shrinkage
            }
            attach(page.rows, to: prefix + disk.path)
            // Even a disk without matching changes contributes its size to a
            // visible ancestor. Sum first so the order of the disks is immaterial.
            var path = disk.path
            while path != directory, let parent = PathRules.parent(of: path) {
                let prior = branches[path] ?? (delta: 0, bytes: 0)
                branches[path] = (prior.delta + delta, prior.bytes.flatMap { sum in disk.bytes.map { sum + $0 } })
                path = parent
            }
        }
        // Attach descendants first so a folder with offsetting changes stays
        // expandable even when its own net amount is zero.
        for path in branches.keys.sorted(by: >) {
            guard let branch = branches[path], let parent = PathRules.parent(of: path) else { continue }
            let id = prefix + path, existing = nodes[id]
            let delta = (existing?.delta ?? 0) + branch.delta
            let matches = delta != 0 && (options.meetsMinimumOnly != true || delta.magnitude >= minimum)
            guard existing != nil || children[id] != nil || matches else { continue }
            if existing == nil { children[parent == directory ? "" : prefix + parent, default: []].append(id) }
            let local = existing?.allocated ?? sizes[path] ?? 0
            nodes[id] = Row(id: id, path: path, kind: .folder, level: 0, delta: delta, expanded: existing?.expanded,
                            allocated: branch.bytes.map { local + $0 }, estimatedAllocation: estimates[path])
        }
        var result = [Row]()
        func emit(_ parent: String, level: Int) {
            for id in children[parent] ?? [] {
                guard result.count < options.limit else { truncated = true; return }
                guard let row = nodes[id] else { continue }
                var open = row.expanded
                if row.kind == .folder, children[id] != nil {
                    open = (level < initialDepth) != options.toggled.contains(id)
                }
                result.append(Row(id: row.id, path: row.path, kind: row.kind, level: level,
                                  delta: row.delta, expanded: open, allocated: row.allocated,
                                  estimatedAllocation: row.estimatedAllocation))
                if open == true { emit(id, level: level + 1) }
            }
        }
        emit("", level: 0)
        return Self(growth: growth, shrinkage: shrinkage, unknown: unknown, net: net, rows: result, truncated: truncated,
                    initialDepth: initialDepth, timeline: timeline)
    }
}
