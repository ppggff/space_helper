import XCTest
@testable import SpaceHelperCore

final class CompactColumnsTests: XCTestCase {
    func testLookupRecencyMatchesWeightedOrderAndReusesSlots() throws {
        let limit = 11
        var cache = LookupRecency(limit: limit)
        var order: [UInt32] = []
        var slots: [UInt32: Int] = [:]
        func cost(_ id: UInt32) -> Int { id.isMultiple(of: 3) ? 2 : 1 }
        for step in 0..<4_096 {
            if step == 2_000 {
                cache.removeAll()
                order.removeAll()
                slots.removeAll()
            }
            let id = UInt32((step * 103 + step / 11) % (step.isMultiple(of: 4) ? 3 : 29))
            if let slot = slots[id] {
                order.removeAll { $0 == id }
                if step.isMultiple(of: 5) {
                    cache.remove(slot, cost: cost(id))
                    slots.removeValue(forKey: id)
                    continue
                }
                cache.touch(slot)
            } else {
                let slot = cache.insert(id, cost: cost(id))
                XCTAssertTrue((1...limit + 1).contains(slot))
                XCTAssertFalse(slots.values.contains(slot))
                slots[id] = slot
            }
            order.append(id)
            while order.reduce(0, { $0 + cost($1) }) > limit {
                let oldest = order.removeFirst()
                XCTAssertEqual(cache.victim, oldest)
                cache.remove(try XCTUnwrap(slots.removeValue(forKey: oldest)), cost: cost(oldest))
            }
            XCTAssertNil(cache.victim)
        }
    }

    func testDirectoryInodesDeduplicatesAcrossGrowthAndIntegerWidths() {
        let upper = UInt64(UInt32.max) + 1
        let special: [UInt64] = [0, 1, upper - 1, upper, upper + 1, UInt64.max]
        let clustered = (1...4_096).map { UInt64($0) * 1_024 }
        var inodes = DirectoryInodes(estimatedCount: 48)

        for inode in special + clustered {
            XCTAssertTrue(inodes.insert(inode))
        }
        for inode in (special + clustered).reversed() {
            XCTAssertFalse(inodes.insert(inode))
        }
        XCTAssertTrue(inodes.insert(upper + 1_024))
    }

    func testDirectoryRanksAcrossBitmapGroups() {
        let directoryRows = [0, 31, 32, 63, 95, 32_767, 32_768, 32_771]
        let indices = Dictionary(uniqueKeysWithValues: directoryRows.enumerated().map { ($1, Int32($0)) })
        var ranks = DirectoryRanks()
        ranks.reserveCapacity(32_773)
        for row in 0..<32_773 {
            ranks.append(isDirectory: indices[row] != nil)
        }
        let frozen = ranks
        for _ in 0..<40 { ranks.append(isDirectory: true) }

        XCTAssertEqual(frozen.directoryCount, directoryRows.count)
        XCTAssertEqual(ranks[32_773], Int32(directoryRows.count))
        let expected = (0..<frozen.count).map { indices[$0] ?? -1 }
        XCTAssertEqual((0..<frozen.count).map { frozen[$0] }, expected)
        for row in [0, 31, 32, 33, 64, 32_768, 32_772, frozen.count] {
            XCTAssertEqual(frozen.rank(before: row), directoryRows.filter { $0 < row }.count)
        }

        var reversedRows = [Int]()
        var reversedRanks = [Int]()
        frozen.forEachDirectoryReversed { row, rank in
            reversedRows.append(row)
            reversedRanks.append(rank)
        }
        XCTAssertEqual(reversedRows, Array(directoryRows.reversed()))
        XCTAssertEqual(reversedRanks, Array(directoryRows.indices.reversed()))

    }

    func testReusingRankAndIntegerPrefixesKeepsTailIndependent() {
        var ranks = DirectoryRanks()
        for row in 0..<513 { ranks.append(isDirectory: row.isMultiple(of: 3)) }
        var shorter = ranks.prefix(rows: 256)
        XCTAssertEqual(shorter.directoryCount, 86)
        shorter.append(isDirectory: true)
        XCTAssertEqual(shorter[256], 86)
        XCTAssertEqual(ranks[256], -1)
        XCTAssertEqual(shorter.rank(before: 257), 87)

        let values = [UInt64](repeating: 97, count: 256) + (0..<512).map { UInt64($0) * 10_000_000 }
        var column = SnapshotResidentColumn()
        values.withUnsafeBytes { column.append($0, as: UInt64.self) }
        for cut in [0, 256, 512, 768] {
            var prefix = column.prefix(rows: cut)
            let suffix = [UInt64.max, 0, 42]
            suffix.withUnsafeBytes { prefix.append($0, as: UInt64.self) }
            XCTAssertEqual((0..<(cut + suffix.count)).map { prefix[$0] }, Array(values.prefix(cut)) + suffix)
        }
        XCTAssertEqual(values.indices.map { column[$0] }, values)
    }

    func testLargeColumnGrowthAndMutationPreserveFrozenRows() {
        var column = ColumnBuffer<UInt64>()
        column.append(3)
        column.append(5)
        column.reserveCapacity(1_048_576)
        let frozen = column

        column[0] = 7
        column.withUnsafeMutableBufferPointer { $0[1] = 11 }
        column.reserveCapacity(2_097_152)
        [13, 17].withUnsafeBufferPointer { column.append(contentsOf: $0) }

        XCTAssertEqual(Array(frozen), [3, 5])
        XCTAssertEqual(Array(column), [7, 11, 13, 17])
        column.removeAll()
        XCTAssertTrue(column.isEmpty)
        XCTAssertEqual(Array(frozen), [3, 5])
    }

    func testFrozenLargeColumnAndWriterKeepIndependentPages() {
        var writer = ColumnBuffer(repeating: UInt64(3), count: 1_048_577)
        var frozen = writer
        writer[0] = 5
        frozen[writer.count - 1] = 7

        XCTAssertEqual(frozen[0], 3)
        XCTAssertEqual(writer[writer.count - 1], 3)
        writer.removeAll()
        XCTAssertEqual(frozen[0], 3)
        XCTAssertEqual(frozen[frozen.count - 1], 7)
    }

    func testDeviceColumnKeepsBothIDsBeyondInlinePairRange() {
        var column = DeviceColumn()
        for value in 0...300 {
            column.append(logical: -Int32(value), physical: UInt64.max - UInt64(value))
        }
        column.append(logical: -300, physical: UInt64.max - 300)
        column.set(at: 300, logical: -255, physical: UInt64.max - 255)
        XCTAssertEqual(column[300], column[255])
        XCTAssertEqual(column[301].logical, -300)
        XCTAssertEqual(column[301].physical, UInt64.max - 300)

        var logical = [Int32]()
        var physical = [UInt64]()
        column.writeValues(\.logical) { logical.append(contentsOf: $0.bindMemory(to: Int32.self)) }
        column.writeValues(\.physical) { physical.append(contentsOf: $0.bindMemory(to: UInt64.self)) }
        XCTAssertEqual(logical, (0..<302).map { column[$0].logical })
        XCTAssertEqual(physical, (0..<302).map { column[$0].physical })
    }

    func testNarrowColumnPreservesSentinelAndOutOfRangeUpdates() {
        var column = NarrowIntegerColumn<Int64, UInt32>()
        let sentinel = Int64(UInt32.max)
        for value in [-1, 0, sentinel, sentinel + 1, Int64.min, Int64.max] {
            column.append(value)
        }
        XCTAssertEqual((0..<6).map { column[$0] }, [-1, 0, sentinel, sentinel + 1, Int64.min, Int64.max])
        column.set(sentinel, at: 0)
        column.set(-17, at: 1)
        column.set(23, at: 2)
        XCTAssertEqual((0..<3).map { column[$0] }, [sentinel, -17, 23])
    }

    func testNarrowColumnWritesSignedValuesAcrossSnapshotBlocks() {
        let blockSize = 32 * 1024
        let sentinel = Int64(UInt32.max)
        let changes = [0: Int64.min, blockSize - 1: sentinel, blockSize: sentinel + 1, blockSize + 1: Int64.max]
        let expected = (0..<(blockSize + 3)).map { changes[$0] ?? Int64($0) }
        var column = NarrowIntegerColumn<Int64, UInt32>()
        for value in expected { column.append(value) }

        var written = [Int64]()
        column.writeValues { written.append(contentsOf: $0.bindMemory(to: Int64.self)) }
        XCTAssertEqual(written, expected)
    }

    func testResidentColumnPreservesFullWidthAtGroupBoundaries() {
        let ranges: [UInt64] = [0, 100, 1_000, 1 << 24, .max]
        let rows = ranges.flatMap { maxValue in
            (0..<256).map { $0.isMultiple(of: 2) ? 0 : maxValue }
        } + [UInt64.max, UInt64.max - 1, UInt64.max - 2]
        var column = SnapshotResidentColumn()
        rows.withUnsafeBytes { column.append($0, as: UInt64.self) }
        column.withReader { reader in
            XCTAssertEqual(rows.indices.map { reader[$0] }, rows)
        }
    }

    func testRelativeColumnPreservesBothValuesWhenPromoted() {
        var column = RelativeColumn<UInt64>()
        for value in 0..<4200 {
            column.append(reference: UInt64(value), paired: UInt64.max - UInt64(value))
        }
        column.append(reference: 5, paired: 5)
        column.set(at: 0, reference: 100, paired: 0)
        XCTAssertEqual(column.reference[0], 100)
        XCTAssertEqual(column[0], 0)
        XCTAssertEqual(column[4199], UInt64.max - 4199)
        XCTAssertEqual(column[4200], 5)
        var written = [UInt64]()
        column.writeDifferences { written.append(contentsOf: $0.bindMemory(to: UInt64.self)) }
        XCTAssertEqual(written, (0..<4201).map { column[$0] ^ column.reference[$0] })
    }

    func testRelativeColumnWritesSparseExceptionsAcrossSnapshotBlocks() {
        let blockSize = 32 * 1024
        let count = 3 * blockSize + 7
        let changes: [Int: UInt64] = [0: 1, blockSize - 1: 0, blockSize: UInt64.max, count - 1: 0]
        var column = RelativeColumn<UInt64>()
        column.reserveCapacity(count)
        for row in 0..<count {
            column.append(reference: UInt64(row), paired: changes[row] ?? UInt64(row))
        }
        XCTAssertNil(column.dense)

        var written = [UInt64]()
        column.writeDifferences { written.append(contentsOf: $0.bindMemory(to: UInt64.self)) }
        XCTAssertEqual(written, (0..<count).map { (changes[$0] ?? UInt64($0)) ^ UInt64($0) })
    }

    func testRelativeColumnRechecksDensityWhenBulkAppendFinishes() {
        var column = RelativeColumn<UInt64>()
        column.beginBulkAppend(estimatedCount: 64_000)
        for value in 0..<4_200 {
            column.append(reference: UInt64(value), paired: UInt64.max - UInt64(value))
        }
        XCTAssertNil(column.dense)

        var shortScan = column
        shortScan.finishBulkAppend()
        XCTAssertEqual(shortScan.dense?.count, 4_200)
        XCTAssertEqual(shortScan[4_199], UInt64.max - 4_199)

        for value in 4_200..<64_000 {
            column.append(reference: UInt64(value), paired: UInt64(value))
        }
        column.finishBulkAppend()
        XCTAssertNil(column.dense)
        XCTAssertEqual(column[4_199], UInt64.max - 4_199)
        XCTAssertEqual(column[63_999], 63_999)
    }
}
