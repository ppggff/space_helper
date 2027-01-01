import SpaceHelperCore

struct SpaceMapSummary {
    private static let leadingCount = 7

    let measure: AllocationMeasure
    let ordered: [SearchResult]
    let visible: [SearchResult]
    let leading: ArraySlice<SearchResult>
    let hiddenCount: Int
    let hiddenAllocated: Int64
    let otherAllocated: Int64

    var otherCount: Int { ordered.count - leading.count }

    init(rows: [SearchResult], minimumAllocated: Int64, measure: AllocationMeasure = .estimated) {
        self.measure = measure
        // The default directory order already matches the map. Share its
        // storage when possible, including when every row passes the filter.
        let needsSort = rows.indices.dropFirst().contains { measure.bytes(rows[$0 - 1]) < measure.bytes(rows[$0]) }
        let ordered = needsSort ? rows.sorted { measure.bytes($0) > measure.bytes($1) } : rows
        let split = ordered.firstIndex { measure.bytes($0) < minimumAllocated } ?? ordered.endIndex
        let visible = split == ordered.endIndex ? ordered : Array(ordered[..<split])
        leading = visible.prefix(Self.leadingCount)
        self.ordered = ordered
        self.visible = visible
        hiddenCount = ordered.count - split
        hiddenAllocated = ordered[split...].reduce(0) { $0 + measure.bytes($1) }
        otherAllocated = hiddenAllocated + visible.dropFirst(Self.leadingCount).reduce(0) { $0 + measure.bytes($1) }
    }

    func otherRows(includesHidden: Bool) -> [SearchResult] {
        if !includesHidden { return Array(visible.dropFirst(leading.count)) }
        let shownOnMap = Set(leading.map(\.id))
        return ordered.filter { !shownOnMap.contains($0.id) }
    }
}
