import SpaceHelperCore

struct SpaceMapSummary {
    static let leadingCount = 7

    let leading: [SearchResult]
    let otherCount: Int
    let otherAllocated: Int64

    init(rows: [SearchResult]) {
        var largest: [(index: Int, size: Int64)] = []
        largest.reserveCapacity(Self.leadingCount + 1)
        var remainingSize: Int64 = 0
        for index in rows.indices {
            let size = rows[index].displayAllocatedSize
            if largest.count == Self.leadingCount, size <= largest[Self.leadingCount - 1].size {
                remainingSize += size
                continue
            }
            // Insert after equal-sized rows to preserve their original order.
            let position = largest.firstIndex { $0.size < size } ?? largest.endIndex
            largest.insert((index, size), at: position)
            if largest.count > Self.leadingCount {
                remainingSize += largest.removeLast().size
            }
        }
        leading = largest.map { rows[$0.index] }
        otherCount = rows.count - largest.count
        otherAllocated = remainingSize
    }
}
