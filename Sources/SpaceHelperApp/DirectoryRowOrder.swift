import Foundation
import SpaceHelperCore

/// A token accompanies a published page only when all its sort keys are
/// distinct. This makes the order of retained rows independent of their
/// positions in the index, even after a rebase.
struct DirectoryRowOrder: Equatable {
    static let eligibleCounts = 256...IndexController.maximumBrowsedDirectoryEntries
    let comparators: [KeyPathComparator<SearchResult>]
    private let locale = Locale.current
    var allocationAscending: Bool?

    // On very large size-ordered pages, most keys (especially zero) tie.
    // Avoid millions of localized path comparisons just to break those ties.
    // Explicit name ordering still uses the original Finder-style comparator.
    func sortPage(_ rows: inout [SearchResult]) {
        guard rows.count > Self.eligibleCounts.upperBound, let ascending = allocationAscending else {
            rows.sort(using: comparators)
            return
        }
        var keys = rows.indices.map { (size: rows[$0].displayAllocatedSize, index: $0) }
        keys.sort {
            if $0.size != $1.size { return ascending ? $0.size < $1.size : $0.size > $1.size }
            return rows[$0.index].id < rows[$1.index].id
        }
        rows = keys.map { rows[$0.index] }
    }

    func sortedPage(_ input: [SearchResult]) -> [SearchResult] {
        var rows = input
        sortPage(&rows)
        return rows
    }

    func sort(_ rows: inout [SearchResult], previous: [SearchResult], priorOrder: Self?) -> Self? {
        guard Self.eligibleCounts.contains(rows.count) else {
            sortPage(&rows)
            return nil
        }
        if previous.isEmpty {
            rows.sort(using: comparators)
            return strictlyOrdered(rows) ? self : nil
        }
        var positions: [String: Int] = [:]
        positions.reserveCapacity(rows.count)
        for i in rows.indices { positions[rows[i].id] = i }
        guard positions.count == rows.count else { rows.sort(using: comparators); return nil }

        let reusable = priorOrder == self
        var retained: [Int] = []
        retained.reserveCapacity(rows.count)
        var edited: [Int] = []
        for row in previous {
            guard let i = positions.removeValue(forKey: row.id) else { continue }
            if reusable && rows[i] != row {
                edited.append(i)
            } else {
                retained.append(i)
            }
        }
        edited.append(contentsOf: positions.values)
        func precedes(_ lhs: Int, _ rhs: Int) -> Bool {
            let result = comparators.compare(rows[lhs], rows[rhs])
            return result == .orderedSame ? lhs < rhs : result == .orderedAscending
        }
        // For sparse changes, keep the strictly ordered survivors and insert
        // only edited/new rows. The input offset reproduces a stable sort on ties.
        if reusable && edited.count <= 32 {
            var strict = true
            for i in edited {
                var lo = 0, hi = retained.count
                while lo < hi {
                    let mid = lo + (hi - lo) / 2
                    if precedes(retained[mid], i) { lo = mid + 1 } else { hi = mid }
                }
                if lo > 0 && comparators.compare(rows[retained[lo - 1]], rows[i]) == .orderedSame ||
                    lo < retained.count && comparators.compare(rows[retained[lo]], rows[i]) == .orderedSame {
                    strict = false
                }
                retained.insert(i, at: lo)
            }
            rows = retained.map { rows[$0] }
            return strict ? self : nil
        }

        // Preserve the useful runs in the previous order for larger changes.
        retained.append(contentsOf: edited)
        retained.sort(by: precedes)
        rows = retained.map { rows[$0] }
        return strictlyOrdered(rows) ? self : nil
    }

    /// The previous page has strictly ordered keys. A tie needs the current
    /// store traversal order, which is available on the full refresh path.
    func applying(paths: Set<String>, replacements: [SearchResult], to previous: [SearchResult]) -> [SearchResult]? {
        if paths.isEmpty { return previous }
        var rows = previous
        rows.removeAll { paths.contains($0.id) }
        guard Self.eligibleCounts.contains(rows.count + replacements.count) else { return nil }
        for row in replacements {
            var lo = 0, hi = rows.count
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                switch comparators.compare(rows[mid], row) {
                case .orderedSame: return nil
                case .orderedAscending: lo = mid + 1
                case .orderedDescending: hi = mid
                }
            }
            rows.insert(row, at: lo)
        }
        return rows
    }

    private func strictlyOrdered(_ rows: [SearchResult]) -> Bool {
        !zip(rows, rows.dropFirst()).contains { comparators.compare($0, $1) == .orderedSame }
    }
}
