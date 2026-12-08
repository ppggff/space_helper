import XCTest
@testable import SpaceHelperCore

final class DedupTotalsTests: XCTestCase {
    private var temporaryDirectory: URL!
    private let scanner = DirectoryScanner()

    override func setUpWithError() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("space-helper-dedup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
    }

    func testSingleLinkFileIsUniqueAndFullyFreeable() throws {
        try Data("payload".utf8).write(to: temporaryDirectory.appendingPathComponent("only.txt"))
        let store = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        let totals = try XCTUnwrap(store.totals(at: temporaryDirectory.path))
        XCTAssertEqual(totals.fileCount, 1)
        XCTAssertGreaterThan(totals.allocatedSize, 0)
        XCTAssertEqual(totals.uniqueAllocatedSize, totals.allocatedSize)
        XCTAssertEqual(totals.freeableSize, totals.allocatedSize)
        XCTAssertEqual(totals.duplicateAllocatedSize, 0)
    }

    func testHardLinksCountOnceInUniqueTotalsAndAreNotFreeable() throws {
        let original = temporaryDirectory.appendingPathComponent("original.bin")
        let linked = temporaryDirectory.appendingPathComponent("linked.bin")
        try Data(repeating: 0x41, count: 64 * 1024).write(to: original)
        XCTAssertEqual(link(original.path, linked.path), 0, "hard link creation failed")
        let store = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        let metadata = try XCTUnwrap(store.record(at: original.path))
        XCTAssertEqual(metadata.linkCount, 2)
        XCTAssertEqual(store.record(at: linked.path)?.identity, metadata.identity)
        let totals = try XCTUnwrap(store.totals(at: temporaryDirectory.path))
        let allocated = Int64(metadata.allocatedSize)
        // raw per-path 口径不变：两个路径各算一次
        XCTAssertEqual(totals.allocatedSize, allocated * 2)
        // 去重后只计一份物理块
        XCTAssertEqual(totals.uniqueAllocatedSize, allocated)
        // 另一个链接仍然存在，删除任一目录项都不会释放空间
        XCTAssertEqual(totals.freeableSize, 0)
        XCTAssertEqual(totals.duplicateAllocatedSize, allocated)
    }

    func testDedupedTotalsPropagateThroughNestedDirectories() throws {
        let nested = temporaryDirectory.appendingPathComponent("a/b")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let original = temporaryDirectory.appendingPathComponent("root.bin")
        let nestedLink = nested.appendingPathComponent("root-link.bin")
        try Data(repeating: 0x42, count: 32 * 1024).write(to: original)
        XCTAssertEqual(link(original.path, nestedLink.path), 0, "hard link creation failed")
        let store = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        let metadata = try XCTUnwrap(store.record(at: original.path))
        let allocated = Int64(metadata.allocatedSize)
        let rootTotals = try XCTUnwrap(store.totals(at: temporaryDirectory.path))
        let middleTotals = try XCTUnwrap(store.totals(at: temporaryDirectory.appendingPathComponent("a").path))
        let nestedTotals = try XCTUnwrap(store.totals(at: nested.path))
        XCTAssertEqual(rootTotals.allocatedSize, allocated * 2)
        XCTAssertEqual(middleTotals.allocatedSize, allocated)
        XCTAssertEqual(nestedTotals.allocatedSize, allocated)
        // 每个路径只持有半份，祖先汇总不会因为跨目录重复计数而膨胀
        XCTAssertEqual(rootTotals.uniqueAllocatedSize, allocated)
        XCTAssertEqual(middleTotals.uniqueAllocatedSize, allocated / 2)
        XCTAssertEqual(nestedTotals.uniqueAllocatedSize, allocated / 2)
        XCTAssertEqual(rootTotals.freeableSize, 0)
        XCTAssertEqual(middleTotals.freeableSize, 0)
        XCTAssertEqual(nestedTotals.freeableSize, 0)
    }

    func testCloneReferenceCountReducesUniqueShareAndBlocksFreeable() throws {
        let file = temporaryDirectory.appendingPathComponent("clone.bin")
        try Data(repeating: 0x43, count: 16 * 1024).write(to: file)
        let store = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        let scanned = try XCTUnwrap(store.record(at: file.path))
        XCTAssertEqual(scanned.cloneReferenceCount, 1)
        let cloned = FileMetadata(
            path: scanned.path,
            name: scanned.name,
            identity: scanned.identity,
            physicalDeviceID: scanned.physicalDeviceID,
            kind: scanned.kind,
            logicalSize: scanned.logicalSize,
            allocatedSize: scanned.allocatedSize,
            dataAllocatedSize: scanned.dataAllocatedSize,
            linkCount: 1,
            cloneID: 99,
            cloneReferenceCount: 4,
            flags: scanned.flags,
            extendedFlags: scanned.extendedFlags,
            modificationSeconds: scanned.modificationSeconds,
            modificationNanoseconds: scanned.modificationNanoseconds
        )
        XCTAssertTrue(store.apply(cloned))
        let totals = try XCTUnwrap(store.totals(at: temporaryDirectory.path))
        let allocated = Int64(scanned.allocatedSize)
        XCTAssertEqual(totals.allocatedSize, allocated)
        // clone 家族共有 4 个引用，按引用均摊
        XCTAssertEqual(totals.uniqueAllocatedSize, allocated / 4)
        // 还有别的 clone 引用，删除本路径不释放块
        XCTAssertEqual(totals.freeableSize, 0)
    }

    func testSharedExtentFlagBlocksFreeable() throws {
        // 部分 COW 之后 APFS 会把 refcount 降为 1 并分配新的 clone ID，
        // 只有 extendedFlags 还保留“仍有共享 extent”的痕迹；此时不得计入可释放
        let partiallyShared = DirectoryTotals.file(
            kind: .file,
            logicalSize: 4096,
            allocatedSize: 4096,
            linkCount: 1,
            cloneReferenceCount: 1,
            extendedFlags: 1
        )
        XCTAssertEqual(partiallyShared.uniqueAllocatedSize, 4096)
        XCTAssertEqual(partiallyShared.freeableSize, 0)
        let exclusive = DirectoryTotals.file(
            kind: .file,
            logicalSize: 4096,
            allocatedSize: 4096,
            linkCount: 1,
            cloneReferenceCount: 1,
            extendedFlags: 0
        )
        XCTAssertEqual(exclusive.freeableSize, 4096)
    }

    func testRemovingLastHardLinkMakesPathFreeable() throws {
        let original = temporaryDirectory.appendingPathComponent("original.bin")
        let linked = temporaryDirectory.appendingPathComponent("linked.bin")
        try Data(repeating: 0x44, count: 8 * 1024).write(to: original)
        XCTAssertEqual(link(original.path, linked.path), 0, "hard link creation failed")
        let store = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        let allocated = Int64(try XCTUnwrap(store.record(at: original.path)).allocatedSize)
        XCTAssertEqual(try XCTUnwrap(store.totals(at: temporaryDirectory.path)).freeableSize, 0)

        // 删掉一个链接后，索引只知道被删除路径的事件；剩余路径的 linkCount 仍是旧值，
        // 因此去重口径和 raw allocated 一样，只保证最近一次事件或校准时刻准确
        try FileManager.default.removeItem(at: linked)
        XCTAssertTrue(store.remove(at: linked.path))
        let remaining = try XCTUnwrap(store.record(at: original.path))
        XCTAssertEqual(remaining.linkCount, 2)
        let staleTotals = try XCTUnwrap(store.totals(at: temporaryDirectory.path))
        XCTAssertEqual(staleTotals.allocatedSize, allocated)
        XCTAssertEqual(staleTotals.uniqueAllocatedSize, allocated / 2)
        XCTAssertEqual(staleTotals.freeableSize, 0)

        // 剩余路径收到自己的事件（或完整校准）后恢复为独占，raw 与去重口径重新一致
        let refreshed = FileMetadata(
            path: remaining.path,
            name: remaining.name,
            identity: remaining.identity,
            physicalDeviceID: remaining.physicalDeviceID,
            kind: remaining.kind,
            logicalSize: remaining.logicalSize,
            allocatedSize: remaining.allocatedSize,
            dataAllocatedSize: remaining.dataAllocatedSize,
            linkCount: 1,
            cloneID: remaining.cloneID,
            cloneReferenceCount: remaining.cloneReferenceCount,
            flags: remaining.flags,
            extendedFlags: remaining.extendedFlags,
            modificationSeconds: remaining.modificationSeconds,
            modificationNanoseconds: remaining.modificationNanoseconds
        )
        XCTAssertTrue(store.apply(refreshed))
        let totals = try XCTUnwrap(store.totals(at: temporaryDirectory.path))
        XCTAssertEqual(totals.allocatedSize, allocated)
        XCTAssertEqual(totals.uniqueAllocatedSize, allocated)
        XCTAssertEqual(totals.freeableSize, allocated)
    }
}
