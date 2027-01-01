import SpaceHelperProtocol
import Foundation
import SpaceHelperCore

struct HistoricalTableQuery: Equatable, Sendable {
    let snapshot: UUID
    let directory: String
    let interval: TimeInterval
    let rapid: Bool
    let threshold: RapidChangeThreshold
    let direction: RapidChangeDirection
    let depth: RapidDepth
    let sort: RapidChangeSort

    struct Row: Identifiable, Sendable {
        let estimate: HistoricalDirectoryPage.Row
        let delta: Int64?
        var remainder = false
        var id: String { estimate.path }
    }

    @MainActor func load(page: HistoricalDirectoryPage, queries: any DirectoryQueries) async throws -> [Row] {
        guard snapshot == page.analysisID, directory == page.directory.path else { throw ServiceFailure.busy }
        let changes = rapid ? try await queries.historicalRapid(directory: directory, snapshotID: snapshot,
            interval: interval, threshold: threshold, direction: direction, depth: depth) : nil
        let work = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let rows: [Row]
            if let changes {
                rows = changes.map { path, entry in
                    Row(estimate: .init(path: path, estimatedBytes: entry.bytes, detailsMissing: false),
                        delta: entry.delta, remainder: entry.remainder)
                }
            } else {
                rows = page.children.map { Row(estimate: $0, delta: page.change?.knownDelta($0.path)) }
            }
            return ordered(rows)
        }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    func ordered(_ rows: [Row]) -> [Row] {
        rows.sorted { lhs, rhs in
            if sort.field == .change, rapid, let a = lhs.delta, let b = rhs.delta {
                return sort.changePrecedes(a, b, lhs.id, rhs.id)
            }
            if sort.field != .name {
                let a = sort.field == .change ? lhs.delta : lhs.estimate.estimatedBytes
                let b = sort.field == .change ? rhs.delta : rhs.estimate.estimatedBytes
                if a != b {
                    guard let a else { return false }
                    guard let b else { return true }
                    return sort.ascending ? a < b : a > b
                }
            }
            let order = lhs.id.localizedStandardCompare(rhs.id)
            return order == .orderedSame ? lhs.id < rhs.id : (sort.ascending ? order == .orderedAscending : order == .orderedDescending)
        }
    }
}

extension TimelineDirectoryChange {
    func knownDelta(_ path: String) -> Int64? {
        if let amount = children[path] { return amount }
        guard coverage.from != nil, !unknownChildren.contains(path), !coverage.incomplete, !coverage.limited else { return nil }
        return 0
    }
}

extension RapidChangeSort {
    func changePrecedes(_ lhs: Int64, _ rhs: Int64, _ leftID: String, _ rightID: String) -> Bool {
        if lhs.magnitude == rhs.magnitude { return leftID < rightID }
        return ascending ? lhs.magnitude < rhs.magnitude : lhs.magnitude > rhs.magnitude
    }
}

struct AnalysisTableQuery: Equatable, Sendable {
    let rows: [DirectoryAnalysis.Row]
    let sort: RapidChangeSort
    let language: InterfaceLanguage
    var allocation = AllocationMeasure.estimated
    static func name(_ row: DirectoryAnalysis.Row, language: InterfaceLanguage) -> String {
        switch row.kind {
        case .folder, .file:
            if row.level >= 6, let parent = PathRules.parentOfNormalizedPath(row.path) {
                "…/" + PathRules.name(of: parent) + "/" + PathRules.name(of: row.path)
            } else { PathRules.name(of: row.path) }
        case .files: language.text(row.delta > 0 ? "直属文件增长" : "直属文件缩小")
        case .otherGrowth: language.text("其他增长")
        case .otherShrinkage: language.text("其他缩小")
        case .unknown: language.text("无法定位")
        }
    }

    func orderedRows() -> [DirectoryAnalysis.Row] {
        let field = sort.field
        guard field == .name || field == .allocated || field == .change else { return rows }
        var children: [String: [DirectoryAnalysis.Row]] = [:]
        var names = [String: String]()
        var parents = [String]()
        for row in rows {
            if Task.isCancelled { return [] }
            if parents.count > row.level { parents.removeLast(parents.count - row.level) }
            children[parents.last ?? "", default: []].append(row)
            parents.append(row.id)
            if field == .name { names[row.id] = Self.name(row, language: language) }
        }
        func append(_ parent: String, to result: inout [DirectoryAnalysis.Row]) {
            guard !Task.isCancelled, let children = children[parent] else { return }
            let siblings = children.sorted {
                let order: ComparisonResult
                switch field {
                case .name: order = (names[$0.id] ?? "").localizedStandardCompare(names[$1.id] ?? "")
                case .allocated:
                    let left = allocation.bytes($0), right = allocation.bytes($1)
                    if (left == nil) != (right == nil) { return left != nil }
                    order = (left ?? 0).compareBytes(right ?? 0)
                default: return sort.changePrecedes($0.delta, $1.delta, $0.id, $1.id)
                }
                if order == .orderedSame { return $0.id < $1.id }
                return sort.ascending ? order == .orderedAscending : order == .orderedDescending
            }
            for row in siblings { result.append(row); append(row.id, to: &result) }
        }
        var result = [DirectoryAnalysis.Row]()
        result.reserveCapacity(rows.count)
        append("", to: &result)
        return result
    }
}

private extension BinaryInteger {
    func compareBytes(_ other: Self) -> ComparisonResult {
        if self == other { return .orderedSame }
        return self < other ? .orderedAscending : .orderedDescending
    }
}
