import Foundation
import SpaceHelperCore

/// Current allocation has its own display preference. The measure used by
/// change reports and historical reconstruction is independent.
enum AllocationMeasure: String, Codable, CaseIterable, Sendable {
    case estimated
    case byPath

    var label: String.LocalizationValue {
        self == .estimated ? "去重估算" : "按路径"
    }

    var column: String.LocalizationValue {
        self == .estimated ? "估算占用" : "已分配"
    }

    func bytes(_ row: SearchResult) -> Int64 {
        self == .estimated ? row.displayUniqueAllocatedSize : row.displayAllocatedSize
    }

    func bytes(_ totals: DirectoryTotals) -> Int64 {
        self == .estimated ? totals.uniqueAllocatedSize : totals.allocatedSize
    }

    func bytes(_ row: DirectoryAnalysis.Row) -> Int64? {
        self == .estimated ? row.estimatedAllocation ?? row.allocated : row.allocated
    }

    func denominator(_ totals: DirectoryTotals?) -> Int64 {
        max(1, totals.map(bytes) ?? 0)
    }
}
