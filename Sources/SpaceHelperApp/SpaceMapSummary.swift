import SpaceHelperCore

struct SpaceMapSummary {
    private static let leadingCount = 7

    let ordered: [SearchResult]
    let visible: [SearchResult]
    let leading: ArraySlice<SearchResult>
    let hiddenCount: Int
    let hiddenAllocated: Int64
    let otherAllocated: Int64

    var otherCount: Int { ordered.count - leading.count }

    init(rows: [SearchResult], minimumAllocated: Int64) {
        // The default directory order already matches the map. Share its
        // storage when possible, including when every row passes the filter.
        let needsSort = rows.indices.dropFirst().contains { rows[$0 - 1].displayAllocatedSize < rows[$0].displayAllocatedSize }
        let ordered = needsSort ? rows.sorted { $0.displayAllocatedSize > $1.displayAllocatedSize } : rows
        let split = ordered.firstIndex { $0.displayAllocatedSize < minimumAllocated } ?? ordered.endIndex
        let visible = split == ordered.endIndex ? ordered : Array(ordered[..<split])
        leading = visible.prefix(Self.leadingCount)
        self.ordered = ordered
        self.visible = visible
        hiddenCount = ordered.count - split
        hiddenAllocated = ordered[split...].reduce(0) { $0 + $1.displayAllocatedSize }
        otherAllocated = hiddenAllocated + visible.dropFirst(Self.leadingCount).reduce(0) { $0 + $1.displayAllocatedSize }
    }

    func otherRows(includesHidden: Bool) -> [SearchResult] {
        if !includesHidden { return Array(visible.dropFirst(leading.count)) }
        let shownOnMap = Set(leading.map(\.id))
        return ordered.filter { !shownOnMap.contains($0.id) }
    }

    static func verifyMinimumSize() throws {
        func row(_ id: UInt64, size: UInt64, kind: ItemKind = .file) -> SearchResult {
            let metadata = FileMetadata(path: "/fixture/\(id)", identity: FileIdentity(deviceID: 1, fileID: id),
                                        physicalDeviceID: 1, kind: kind, logicalSize: 1_000, allocatedSize: size,
                                        dataAllocatedSize: size, linkCount: 1, cloneID: nil, cloneReferenceCount: 1,
                                        flags: 0, extendedFlags: 0, modificationSeconds: 0, modificationNanoseconds: 0)
            let totals = kind == .directory ? DirectoryTotals(logicalSize: 1_000, allocatedSize: Int64(size),
                                                             fileCount: 1, directoryCount: 0) : nil
            return SearchResult(metadata: metadata, totals: totals)
        }
        let rows = (0..<8).map { row(UInt64($0), size: UInt64(20 + $0)) }
            + [row(8, size: 10), row(9, size: 9), row(10, size: 0), row(11, size: 2, kind: .directory)]
        let filtered = SpaceMapSummary(rows: rows, minimumAllocated: 10)
        let unfiltered = SpaceMapSummary(rows: rows, minimumAllocated: 0)
        let allOtherRows = filtered.otherRows(includesHidden: true)
        guard filtered.visible.count == 9, filtered.hiddenCount == 3, filtered.hiddenAllocated == 11,
              filtered.otherAllocated == 41, filtered.otherCount == 5,
              filtered.otherRows(includesHidden: false).map(\.displayAllocatedSize) == [20, 10],
              allOtherRows.count == 5, allOtherRows.contains(where: { $0.metadata.kind == .directory }),
              unfiltered.visible.count == 12
        else { throw SelfTest.Failure("Display size threshold did not filter files and folders or changed the treemap totals") }
        print("SPACE_MAP_MINIMUM PASS (inclusive allocated size for files and folders, unchanged other totals)")
    }
}
