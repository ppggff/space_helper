import CryptoKit
import XCTest
@testable import SpaceHelperCore

private extension SnapshotDeltaLog {
    var frames: [SnapshotDelta] {
        get throws {
            var frames: [SnapshotDelta] = []
            try forEachFrame { frames.append($0) }
            return frames
        }
    }
}

final class SnapshotDeltaTests: XCTestCase {
    private let snapshots = SnapshotStore()
    private var directory: URL!
    private var root: String { directory.appendingPathComponent("root").path }
    private var url: URL { directory.appendingPathComponent("index.shidx") }
    private var sidecar: URL { SnapshotStore.deltaURL(for: url) }
    private var volume: String? { FSEventsWatcher.volumeUUID(for: root) }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func record(_ name: String, fileID: UInt64 = 1, bytes: UInt64 = 1, directory: Bool = false,
                        links: UInt32 = 1) -> FileMetadata {
        FileMetadata(path: name.isEmpty ? root : root + "/" + name, name: name,
                     identity: FileIdentity(deviceID: -7, fileID: fileID), physicalDeviceID: 1,
                     kind: directory ? .directory : .file, logicalSize: bytes, allocatedSize: bytes,
                     dataAllocatedSize: bytes, linkCount: links, cloneID: nil, cloneReferenceCount: 0,
                     flags: 0, extendedFlags: 0, modificationSeconds: 1, modificationNanoseconds: 0)
    }

    /// `varied` sizes keep the file large enough for a longer log.
    private func makeBase(count: Int = 11000, varied: Bool = false) throws -> IndexStore {
        let items = (1...count).map { index in
            record("file-\(index)", fileID: UInt64(index + 10),
                   bytes: varied && index > 1_000 ? (UInt64(index) &* 0x9E37_79B9_7F4A_7C15) >> 24 : 1)
        }
        let store = IndexStore(rootPath: root, records: [record("", directory: true)] + items, lastEventID: 45)
        try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: volume), to: url)
        XCTAssertLessThan(store.mappedByteCount, SnapshotDelta.minimumBaseBytes)
        return store
    }

    /// More work than the log of this base accepts, so the next save rewrites it.
    private func exceedLog(_ store: IndexStore) {
        for index in 0..<16_385 {
            XCTAssertTrue(store.insert(record("filler-\(index)", fileID: UInt64(200_000 + index))))
        }
    }

    private func reopen() throws -> IndexStore {
        try snapshots.store(from: snapshots.load(from: url, expectedRoot: root))
    }

    private func controller(_ store: IndexStore, interval: TimeInterval = 3600) -> IndexController {
        let controller = IndexController(rootPath: root, store: store, savedFSEventsUUID: volume)
        controller.configurePersistence(at: url, options: PersistenceOptions(interval: interval))
        return controller
    }

    func testAdjacentMovesKeepLiveSiblingLinksAcrossBatchesAndCheckpoints() throws {
        let original = try makeBase(count: 2_048)
        let expected = try reopen()
        let store = try reopen()
        let writer = controller(store)
        let folder = record("other", fileID: 500_000, directory: true)
        for index in [store, expected, original] { XCTAssertTrue(index.insert(folder)) }
        let items = (1...768).map { i in
            record((i.isMultiple(of: 4) ? "other/" : "") + "rename-\(i)", fileID: UInt64(10 + i), bytes: UInt64(i))
        }
        let prepared = try XCTUnwrap(store.prepareUpdates(items, movingFiles: true) { $0 })
        let fresh = try XCTUnwrap(original.prepareUpdates(items, movingFiles: true) { $0 })
        let hints = try XCTUnwrap(prepared.moveHints())
        let otherHints = try XCTUnwrap(fresh.moveHints())
        var siblings: IndexStore.EventParent?, otherSiblings: IndexStore.EventParent?
        // Invalidate a prepared link before the batch. Unlink must validate
        // it even when the previous sibling was just moved elsewhere.
        for index in [store, expected, original] {
            XCTAssertTrue(index.apply(record("intermediate", fileID: 50)))
            XCTAssertTrue(index.remove(at: root + "/file-770"))
        }
        for item in items.reversed() {
            let parent = PathRules.parentOfNormalizedPath(item.path)
            XCTAssertTrue(store.applyEvent(item, parentPath: parent, siblings: &siblings, previous: prepared, moves: hints))
            XCTAssertTrue(original.applyEvent(item, parentPath: parent, siblings: &otherSiblings, previous: fresh, moves: otherHints))
            XCTAssertTrue(expected.apply(item))
        }
        for path in [root, folder.path] {
            XCTAssertEqual(store.directoryContents(at: path), expected.directoryContents(at: path))
            XCTAssertEqual(original.directoryContents(at: path), expected.directoryContents(at: path))
        }
        XCTAssertEqual(store.totals, expected.totals)
        store.setLastEventID(88)
        writer.stop()
        let reloaded = try reopen()
        XCTAssertEqual(reloaded.records, expected.records)
        XCTAssertEqual(reloaded.lastEventID, 88)
    }

    func testPreparedReplacementsAndRenamesKeepSiblingOrderAndReplay() throws {
        let store = try makeBase()
        let reference = try reopen()
        let writer = controller(store)
        let updates = (1...96).map { i in
            i.isMultiple(of: 3)
                ? record("file-\(i)", fileID: UInt64(20_000 + i), bytes: 37)
                : record("moved-\(i)", fileID: UInt64(10 + i), bytes: 48)
        }
        let prepared = try XCTUnwrap(store.prepareUpdates(updates) { $0 })
        // Invalidate one prepared source, move an adjacent sibling first and
        // leave several stale predecessor hints behind.
        let extra = [record("file-1", fileID: 11, bytes: 512),
                     record("intermediate", fileID: 12, bytes: 300)]
        for row in extra + updates.reversed() {
            XCTAssertTrue(store.apply(row, previous: prepared))
            XCTAssertTrue(reference.apply(row))
        }
        XCTAssertEqual(store.directoryContents(at: root), reference.directoryContents(at: root))
        XCTAssertEqual(store.totals, reference.totals)
        store.setLastEventID(88)
        writer.stop()
        let restored = try reopen()
        XCTAssertEqual(restored.lastEventID, 88)
        XCTAssertTrue(restored.records == reference.records)
        XCTAssertEqual(restored.totals, reference.totals)
    }

    func testRenumberingTheDeviceKeepsTheLaterCheckpoint() throws {
        let store = try makeBase(count: 40_000, varied: true)
        let base = try Data(contentsOf: url)
        let writer = controller(store)
        XCTAssertTrue(store.apply(record("file-7", fileID: 17, bytes: 4_096)))
        XCTAssertTrue(store.apply(record("added", fileID: 90_000, bytes: 8_192)))
        store.remove(at: root + "/file-9")
        store.setLastEventID(77)
        writer.stop()
        XCTAssertEqual(try Data(contentsOf: url), base)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecar.path))
        let before = try snapshots.load(from: url, expectedRoot: root)
        let device = try XCTUnwrap(DirectoryScanner().metadata(at: root))

        let opened = try snapshots.open(url, expectedRoot: root)
        let after = snapshots.restore(try XCTUnwrap(snapshots.relocating(opened, to: opened.store.rootPath, at: url)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
        XCTAssertEqual(after.checkpointID, before.checkpointID)
        XCTAssertEqual(after.lastEventID, 77)
        let records = after.store.records, expected = before.store.records
        XCTAssertEqual(Set(records.keys), Set(expected.keys))
        XCTAssertEqual(records[root + "/file-7"]?.allocatedSize, 4_096)
        XCTAssertNotNil(records[root + "/added"])
        XCTAssertNil(records[root + "/file-9"])
        XCTAssertTrue(records.values.allSatisfy {
            $0.identity.deviceID == device.identity.deviceID && $0.physicalDeviceID == device.physicalDeviceID
        })
        XCTAssertEqual(after.store.totals(at: root), before.store.totals(at: root))
    }

    func testPreparedRenameFollowsAMovedParentAndReusedSourcePath() throws {
        let parent = record("before", fileID: 2, directory: true)
        let rows = (1...64).map { record("before/file-\($0)", fileID: UInt64(10 + $0)) }
        let store = IndexStore(rootPath: root, records: [record("", directory: true), parent] + rows)
        try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: volume), to: url)
        let moved = (1...64).map { record("after/new-\($0)", fileID: UInt64(10 + $0), bytes: 9) }
        let prepared = try XCTUnwrap(store.prepareUpdates(moved) { $0 })
        let after = record("after", fileID: 2, directory: true)
        XCTAssertTrue(store.apply(after))
        XCTAssertTrue(store.apply(record("after/file-1", fileID: 300, bytes: 77)))
        for item in moved { XCTAssertTrue(store.apply(item, previous: prepared)) }
        let expected = IndexStore(rootPath: root, records: [record("", directory: true), after,
                                                            record("after/file-1", fileID: 300, bytes: 77)] + moved)
        XCTAssertTrue(store.records == expected.records)
        XCTAssertEqual(store.totals, expected.totals)
    }

    func testRepeatedScatteredListingTracksOverridesRemovalsAndNewBase() throws {
        let folder = record("hot", fileID: 2, directory: true)
        let archives = record("archive", fileID: 3, directory: true)
        let column = BinaryColumn.logicalSizes
        let width = column.blockBytes / column.stride
        let blocks = MappedBinaryBase.cachedBlocksPerColumn + 1
        var all = [record("", directory: true), folder, archives]
        var items: [FileMetadata] = []
        for block in 0..<blocks {
            for offset in 0..<16 {
                let i = block * 16 + offset
                let item = record("hot/row-\(i)", fileID: UInt64(i + 100))
                items.append(item)
                all.append(item)
            }
            for i in 0..<(width - 16) {
                let id = width * block + i
                all.append(record("archive/pad-\(id)", fileID: UInt64(10_000 + id)))
            }
        }
        let store = IndexStore(rootPath: root, records: all)
        func save() throws {
            try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: volume), to: url)
        }
        var removed: [String] = []
        func reconcile() throws {
            try store.reconcileChildren(of: folder.path, with: items, didRemove: { removed.append($0) },
                                        needsDeepScan: { _ in XCTFail("Unexpected directory change") })
        }
        try save()
        let initial = store.revision
        try reconcile()
        try reconcile()
        XCTAssertEqual(store.revision, initial)
        XCTAssertTrue(store.apply(record("hot/row-0", fileID: 100, bytes: 99)))
        items[1] = record("hot/row-1", fileID: 500, bytes: 123)
        let deleted = items.removeLast()
        try reconcile()
        XCTAssertEqual(removed, [deleted.path])
        XCTAssertEqual(store.record(at: items[0].path), items[0])
        XCTAssertEqual(store.record(at: items[1].path), items[1])
        XCTAssertNil(store.record(at: deleted.path))
        try save()
        // Reusing a stale row from the previous base would incorrectly
        // classify this reversal as a no-op.
        items[1] = record("hot/row-1", fileID: 101)
        items.append(record("hot/row-\(items.count)", fileID: 501, bytes: 55))
        try reconcile()
        XCTAssertEqual(removed, [deleted.path])
        for item in items { XCTAssertEqual(store.record(at: item.path), item) }
        let revision = store.revision
        try reconcile()
        XCTAssertEqual(store.revision, revision)
    }

    func testWarmListingKeepsRemovalOrderForSparseAndLargeChanges() throws {
        let folder = record("", directory: true)
        let files = (1...300).map { record("item-\($0)", fileID: UInt64($0 + 20)) }
        for count in [1, 8, 128, 129] {
            let store = IndexStore(rootPath: root, records: [folder] + files)
            XCTAssertEqual(store.record(at: files[0].path), files[0])
            let removed = Set(files.dropFirst(10).prefix(count).map(\.path))
            let remaining = files.filter { !removed.contains($0.path) }
            let expected = store.directoryContents(at: root).map(\.id).filter(removed.contains)
            var actual: [String] = []
            try store.reconcileChildren(of: root, with: remaining, didRemove: { actual.append($0) },
                                        needsDeepScan: { _ in XCTFail("Unexpected directory change") })
            XCTAssertEqual(actual, expected)
            let fresh = IndexStore(rootPath: root, records: [folder] + remaining)
            XCTAssertEqual(store.directoryContents(at: root), fresh.directoryContents(at: root))
            XCTAssertEqual(store.totals, fresh.totals)
        }
    }

    func testMappedListingUsesLiveNamesAcrossPreparedBatches() throws {
        let column = BinaryColumn.logicalSizes
        let rowsPerBlock = column.blockBytes / column.stride
        let count = rowsPerBlock * (MappedBinaryBase.cachedBlocksPerColumn + 1)
        let store = try makeBase(count: count)
        let writer = controller(store)
        let directory = record("", directory: true)
        // Visit more blocks than fit in cache before moving a prepared row.
        // Its old name is reused later in the same batch.
        let order = (1...rowsPerBlock).flatMap { stride(from: $0, through: count, by: rowsPerBlock) }
        XCTAssertTrue(store.apply(record("file-4", fileID: 14, bytes: 41)))
        var listing: [FileMetadata] = []
        for i in order where i != 3 {
            switch i {
            case 2:
                listing.append(record("moved", fileID: 17, bytes: 80))
                listing.append(record("file-2", fileID: UInt64(count + 102), directory: true))
            case 7: listing.append(record("file-7", fileID: UInt64(count + 107), bytes: 42))
            case 4, 4096, 4097, count:
                listing.append(record("file-\(i)", fileID: UInt64(i + 10), bytes: 128))
            default: listing.append(record("file-\(i)", fileID: UInt64(i + 10)))
            }
        }
        var removed: [String] = [], deep: [String] = []
        try store.reconcileChildren(of: root, with: listing, didRemove: { removed.append($0) },
                                    needsDeepScan: { deep.append($0) })
        XCTAssertEqual(removed, [root + "/file-3"])
        XCTAssertEqual(deep, [root + "/file-2"])
        let fresh = IndexStore(rootPath: root, records: [directory] + listing)
        XCTAssertTrue(store.records == fresh.records)
        XCTAssertEqual(store.totals, fresh.totals)
        writer.stop()
        let restored = try reopen()
        XCTAssertTrue(restored.records == fresh.records)
        XCTAssertEqual(restored.totals, fresh.totals)
    }

    func testDirectoryPageIgnoresSiblingBurstsAndChecksBothMoveEndpoints() throws {
        let folder = record("view", fileID: 2, directory: true)
        let sibling = record("view-old", fileID: 3, directory: true)
        let nested = record("view/sub", fileID: 4, directory: true)
        let store = IndexStore(rootPath: root, records: [record("", directory: true), folder, sibling, nested])
        let page = store.trackDirectoryPage(at: folder.path)
        for i in 0..<300 {
            XCTAssertTrue(store.apply(record("view-old/f\(i)", fileID: UInt64(100 + i))))
        }
        XCTAssertTrue(try XCTUnwrap(store.directoryRowChanges(at: folder.path, since: page)).paths.isEmpty)
        let moved = record("view/sub/new", fileID: 100)
        XCTAssertTrue(store.move(from: sibling.path + "/f0", to: moved.path, metadata: moved))
        let into = try XCTUnwrap(store.directoryRowChanges(at: folder.path, since: page))
        XCTAssertEqual(into.paths, [nested.path])
        XCTAssertEqual(into.rows, store.directoryContents(at: folder.path))
        let next = store.trackDirectoryPage(at: folder.path)
        let out = record("view-old/returned", fileID: 100)
        XCTAssertTrue(store.move(from: moved.path, to: out.path, metadata: out))
        XCTAssertEqual(store.directoryRowChanges(at: folder.path, since: next)?.paths, [nested.path])
        let subtree = store.trackDirectoryPage(at: nested.path)
        let renamed = record("renamed", fileID: 2, directory: true)
        XCTAssertTrue(store.move(from: folder.path, to: renamed.path, metadata: renamed))
        XCTAssertNil(store.directoryRowChanges(at: nested.path, since: subtree))
    }

    func testDirectoryPageSplitsBeforeCombiningMark() throws {
        let folder = record("view", fileID: 2, directory: true)
        let nested = record("view/\u{301}sub", fileID: 3, directory: true)
        let store = IndexStore(rootPath: root, records: [record("", directory: true), folder, nested])
        let page = store.trackDirectoryPage(at: folder.path)
        XCTAssertTrue(store.apply(record("view/\u{301}sub/file", fileID: 4)))
        let changed = try XCTUnwrap(store.directoryRowChanges(at: folder.path, since: page))
        XCTAssertEqual(changed.paths, [nested.path])
        XCTAssertEqual(changed.rows, store.directoryContents(at: folder.path))
    }

    func testDirectoryPageFallsBackForEquivalentParentSpelling() throws {
        let folder = record("caf\u{e9}", fileID: 2, directory: true)
        let nested = record("caf\u{e9}/\u{301}sub", fileID: 3, directory: true)
        let store = IndexStore(rootPath: root, records: [record("", directory: true), folder, nested])
        let page = store.trackDirectoryPage(at: folder.path)
        // The slash before the first combining mark isn't a whole Character.
        XCTAssertTrue(store.apply(record("cafe\u{301}/\u{301}sub/new", fileID: 4)))
        XCTAssertNil(store.directoryRowChanges(at: folder.path, since: page))
        XCTAssertEqual(store.directoryContents(at: folder.path).first?.totals?.fileCount, 1)
    }

    func testDirectoryPageFallsBackAfterRelevantRowAndWorkLimits() throws {
        let store = IndexStore(rootPath: root, records: [record("", directory: true)])
        let first = store.trackDirectoryPage(at: root)
        for i in 1...32 {
            XCTAssertTrue(store.apply(record("item-\(i)", fileID: UInt64(i + 10))))
        }
        XCTAssertEqual(store.directoryRowChanges(at: root, since: first)?.paths.count, 32)
        XCTAssertTrue(store.apply(record("last", fileID: 100)))
        XCTAssertNil(store.directoryRowChanges(at: root, since: first))
        let second = store.trackDirectoryPage(at: root)
        for size in 2...129 {
            XCTAssertTrue(store.apply(record("last", fileID: 100, bytes: UInt64(size))))
        }
        let edits = try XCTUnwrap(store.directoryRowChanges(at: root, since: second))
        XCTAssertEqual(edits.paths, [root + "/last"])
        XCTAssertEqual(edits.rows.first?.metadata.allocatedSize, 129)
        XCTAssertTrue(store.apply(record("last", fileID: 100, bytes: 130)))
        XCTAssertNil(store.directoryRowChanges(at: root, since: second))
    }

    func testRemovingMixedSubtreeRetainsAdjacentSiblingsAndReaddedPaths() throws {
        let folders = ["before", "removed", "after", "removed/sub"].enumerated().map {
            record($0.element, fileID: UInt64($0.offset + 2), directory: true)
        }
        let base = [record("", directory: true)] + folders
        let files = (0..<512).map { record("removed/sub/f\($0)", fileID: UInt64(100 + $0)) }
        let store = IndexStore(rootPath: root, records: base + files)
        try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: volume), to: url)
        let extra = record("removed/new", fileID: 1000)
        XCTAssertTrue(store.apply(extra))
        let survivor = record("after/moved", fileID: 101)
        XCTAssertTrue(store.move(from: files[1].path, to: survivor.path, metadata: survivor))
        XCTAssertNotNil(store.record(at: files[2].path))
        XCTAssertTrue(store.remove(at: folders[1].path))
        XCTAssertNil(store.record(at: extra.path))
        XCTAssertNil(store.record(at: files[2].path))
        XCTAssertEqual(store.childPaths(at: root), [folders[0].path, folders[2].path])
        XCTAssertEqual(store.record(at: survivor.path), survivor)
        XCTAssertTrue(store.apply(folders[1]))
        XCTAssertTrue(store.apply(folders[3]))
        XCTAssertTrue(store.apply(files[2]))
        let fresh = IndexStore(rootPath: root, records: base + [survivor, files[2]])
        XCTAssertEqual(store.records, fresh.records)
        XCTAssertEqual(store.totals, fresh.totals)
        try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: volume), to: url)
        let restored = try reopen()
        XCTAssertEqual(restored.records, fresh.records)
        XCTAssertEqual(restored.totals, fresh.totals)
    }

    func testBatchedUnlinksMatchSequentialRemovalWithMixedParentsAndOverlaps() throws {
        let dirs = ["a", "b", "a/nested"].enumerated().map {
            record($0.element, fileID: UInt64(2 + $0.offset), directory: true)
        }
        let files = (0..<240).map { i in
            record(["a", "b", "a/nested"][i % 3] + "/f\(i)", fileID: UInt64(100 + i))
        }
        let all = [record("", directory: true)] + dirs + files
        let expected = IndexStore(rootPath: root, records: all)
        let actual = IndexStore(rootPath: root, records: all)
        try snapshots.save(snapshots.makeSnapshot(from: actual, fsEventsUUID: volume), to: url)
        var paths = (0..<165).map { files[($0 * 71) % files.count].path }
        paths.insert(dirs[2].path, at: 26)
        paths.append(paths[9])
        paths.append(root + "/missing")
        let journal = actual.beginSaveChanges()
        for path in paths { expected.remove(at: path) }
        actual.removeBatch(paths)
        XCTAssertEqual(actual.records, expected.records)
        XCTAssertEqual(actual.totals, expected.totals)
        XCTAssertEqual(actual.children, expected.children)
        for dir in dirs {
            XCTAssertEqual(actual.directoryContents(at: dir.path), expected.directoryContents(at: dir.path))
        }
        let replay = try reopen()
        XCTAssertTrue(actual.installSavedBase(replay, changes: journal))
        XCTAssertEqual(actual.records, expected.records)
        XCTAssertEqual(actual.totals, expected.totals)
        XCTAssertEqual(actual.children, expected.children)
    }

    func testReplacementComparesLivePathsAcrossMovesAndReordering() throws {
        let top = record("", directory: true)
        let left = record("left", fileID: 2, directory: true)
        let right = record("right", fileID: 3, directory: true)
        let first = record("left/same", fileID: 4)
        let second = record("right/same", fileID: 5)
        let old = IndexStore(rootPath: root, records: [top, left, right, first, second, record("gone", fileID: 6)])
        try snapshots.save(snapshots.makeSnapshot(from: old, fsEventsUUID: volume), to: url)
        XCTAssertTrue(old.remove(at: root + "/gone"))
        XCTAssertTrue(old.apply(record("left/same", fileID: 4, bytes: 7)))
        let moved = record("moved", fileID: 2, directory: true)
        XCTAssertTrue(old.move(from: left.path, to: moved.path, metadata: moved))
        let renamed = record("moved/same", fileID: 4, bytes: 7)
        let sibling = record("moved/\u{301}a", fileID: 7)
        XCTAssertTrue(old.apply(sibling))
        let fresh = IndexStore(rootPath: root, records: [top, right, second, moved, renamed])
        XCTAssertTrue(fresh.apply(sibling))
        XCTAssertTrue(old.hasSameContent(as: fresh))
        XCTAssertTrue(fresh.hasSameContent(as: old))
        let swapped = IndexStore(rootPath: root, records: [
            top, right, moved, record("moved/same", fileID: 5), record("right/same", fileID: 4, bytes: 7)
        ])
        XCTAssertTrue(swapped.apply(sibling))
        XCTAssertEqual(old.totals(at: root), swapped.totals(at: root))
        XCTAssertFalse(old.hasSameContent(as: swapped))
    }

    func testReplacementRechecksAfterEitherSideChanges() throws {
        let top = record("", directory: true)
        let original = record("original", fileID: 2)
        let live = IndexStore(rootPath: root, records: [top, original])
        let replacement = IndexStore(rootPath: root, records: [top, original])
        let work = try XCTUnwrap(live.prepareComparison(with: replacement, cancellation: ScanCancellation()))
        let revision = live.revision
        live.takeContents(from: replacement, comparison: work())
        XCTAssertEqual(live.revision, revision)

        for store in [live, replacement] {
            let compare = try XCTUnwrap(live.prepareComparison(with: replacement, cancellation: ScanCancellation()))
            let result = compare()
            let path = try XCTUnwrap(store.childPaths(at: root).first)
            let target = store === live ? "during-live" : "during-replacement"
            let moved = record(target, fileID: 2)
            XCTAssertTrue(store.move(from: path, to: moved.path, metadata: moved))
            let before = live.revision
            live.takeContents(from: replacement, comparison: result)
            XCTAssertEqual(live.revision, before + 1)
            XCTAssertEqual(live.records, replacement.records)
        }
    }

    func testLookupEvictionAfterGrowingAndShrinkingDirectory() throws {
        let roots = (0..<1700).map { record("d\($0)", fileID: UInt64(1000 + $0), directory: true) }
        let files = (0..<32).map { record("d0/f\($0)", fileID: UInt64(4000 + $0)) }
        let neighbors = (0..<8).map { record("d1/f\($0)", fileID: UInt64(5000 + $0)) }
        let store = IndexStore(rootPath: root, records: [record("", directory: true)] + roots + files + neighbors)
        try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: volume), to: url)
        XCTAssertEqual(store.record(at: files[0].path), files[0])
        XCTAssertEqual(store.record(at: neighbors[0].path), neighbors[0])
        // Cross both thresholds, evict the original lookups, then reverse the move.
        let added = record("d0/new", fileID: 3000)
        XCTAssertTrue(store.apply(added))
        let moved = added.replacing(path: root + "/d1/new")
        XCTAssertTrue(store.move(from: added.path, to: moved.path, metadata: moved))
        for folder in roots.dropFirst(2) {
            XCTAssertNil(store.record(at: folder.path + "/missing"))
        }
        XCTAssertNil(store.record(at: added.path))
        XCTAssertEqual(store.record(at: moved.path), moved)
        XCTAssertTrue(store.remove(at: files[0].path))
        XCTAssertTrue(store.move(from: moved.path, to: added.path, metadata: added))
        XCTAssertEqual(store.record(at: added.path), added)
        XCTAssertNil(store.record(at: moved.path))
        XCTAssertNil(store.record(at: files[0].path))
        XCTAssertEqual(store.childPaths(at: root + "/d0"), Set(files.dropFirst().map(\.path) + [added.path]))
        XCTAssertEqual(store.childPaths(at: root + "/d1"), Set(neighbors.map(\.path)))
    }

    func testCumulativeCheckpointAndCompactionAcrossRestarts() throws {
        let store = try makeBase()
        let base = try Data(contentsOf: url)
        let first = controller(store)
        XCTAssertTrue(store.apply(record("file-1", fileID: 11, bytes: 700)))
        XCTAssertTrue(store.move(from: root + "/file-2", to: root + "/moved", metadata: record("moved", fileID: 12)))
        XCTAssertTrue(store.remove(at: root + "/file-3"))
        XCTAssertTrue(store.insert(record("added", fileID: 22000)))
        let date = Date(timeIntervalSince1970: 12345)
        store.setLastCalibrationDate(date)
        store.recordScanCoverage(excludedPaths: [root + "/ignored"], issues: [ScanIssue(path: root + "/retry", code: 13)], since: 100)
        first.stop()
        XCTAssertEqual(try Data(contentsOf: url), base)
        XCTAssertLessThan(try Data(contentsOf: sidecar).count, 16 * 1024)
        let secondStore = try reopen()
        XCTAssertEqual(secondStore.records, store.records)
        XCTAssertEqual(secondStore.totals, store.totals)
        XCTAssertEqual(secondStore.lastEventID, 100)
        XCTAssertEqual(secondStore.coverage, store.coverage)
        XCTAssertEqual(secondStore.lastCalibrationDate, date)
        let second = controller(secondStore)
        XCTAssertTrue(secondStore.remove(at: root + "/file-4"))
        secondStore.setLastEventID(110)
        second.stop()
        let thirdStore = try reopen()
        XCTAssertEqual(thirdStore.records, secondStore.records)
        XCTAssertEqual(thirdStore.lastEventID, 110)
        let third = controller(thirdStore)
        thirdStore.setLastEventID(111)
        third.stop()
        XCTAssertEqual(try reopen().lastEventID, 111)
        XCTAssertEqual(try Data(contentsOf: url), base)
        try third.saveSnapshot(to: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
        XCTAssertEqual(try reopen().records, thirdStore.records)
    }

    func testMovedAncestorDeletesUpdatedChildrenAtLivePathsAfterNameReuse() throws {
        let initial = try makeBase()
        XCTAssertTrue(initial.insert(record("before", fileID: 2, directory: true)))
        XCTAssertTrue(initial.insert(record("before/sub", fileID: 3, directory: true)))
        for i in 1...3 {
            XCTAssertTrue(initial.insert(record("before/sub/child-\(i)", fileID: UInt64(3 + i))))
        }
        try snapshots.save(snapshots.makeSnapshot(from: initial, fsEventsUUID: volume), to: url)
        let store = try reopen()
        let writer = controller(store)
        for i in 1...3 {
            XCTAssertTrue(store.apply(record("before/sub/child-\(i)", fileID: UInt64(3 + i), bytes: 42)))
        }
        XCTAssertTrue(store.apply(record("after", fileID: 2, directory: true)))
        XCTAssertEqual(store.record(at: root + "/after/sub/child-1")?.path, root + "/after/sub/child-1")
        XCTAssertTrue(store.remove(at: root + "/after/sub/child-1"))
        XCTAssertTrue(store.insert(record("before", fileID: 7, directory: true)))
        XCTAssertTrue(store.insert(record("before/sub", fileID: 8, directory: true)))
        let replacement = record("before/sub/child-2", fileID: 9, bytes: 93)
        XCTAssertTrue(store.insert(replacement))
        let movedAgain = record("after/sub/renamed", fileID: 6, bytes: 42)
        XCTAssertTrue(store.apply(movedAgain))
        store.removeBatch([root + "/after/sub/child-2"] + (1...7).map { root + "/absent-\($0)" })
        store.setLastEventID(123)
        try writer.stopForTermination()
        let delta = try XCTUnwrap(SnapshotDeltaLog.read(beside: url)).last
        let removed = delta.mutations.compactMap { mutation -> String? in
            if case let .remove(path) = mutation { return path }
            return nil
        }
        XCTAssertEqual(removed, [root + "/after/sub/child-1", root + "/after/sub/child-2"])
        let restored = try reopen()
        XCTAssertEqual(restored.lastEventID, 123)
        XCTAssertEqual(restored.record(at: replacement.path), replacement)
        XCTAssertNil(restored.record(at: root + "/after/sub/child-2"))
        XCTAssertEqual(restored.record(at: movedAgain.path), movedAgain)
        XCTAssertNil(restored.record(at: root + "/after/sub/child-3"))
        XCTAssertTrue(restored.records == store.records)
        XCTAssertEqual(restored.totals, store.totals)
    }

    private func writeLog(_ mutations: [IndexStore.SaveChanges.Mutation], onto base: IndexStore, records: Int) throws {
        let checkpoint = SnapshotDelta(baseHeader: try MappedBinaryBase(url: url).header, mutations: mutations, eventID: 99,
                                       calibrationDate: nil, savedAt: Date(), coverage: base.coverage, recordCount: records)
        XCTAssertTrue(try PendingDelta(checkpoint).write(beside: url))
    }

    /// The index opens with its base and every read sees a complete state of the replay.
    func testReadsRunWhileCheckpointsAreReplayed() throws {
        // The log may take a quarter of the size of its base.
        let base = try makeBase(count: 60_000, varied: true)
        let added = 4_000
        // Enough work for a pause, which needs a few milliseconds.
        let removed = 3_000
        try writeLog((0..<added).map { .insert(record("new-\($0)", fileID: UInt64(100_000 + $0))) }
                        + (1...removed).map { .remove(root + "/file-\($0)") }, onto: base,
                     records: base.recordCount + added - removed)
        let opened = try snapshots.open(url, expectedRoot: root)
        let controller = IndexController(rootPath: root, store: opened.store, savedFSEventsUUID: opened.fsEventsUUID)
        func read() -> (records: Int, files: Int64) {
            controller.withPresentationStore { ($0.recordCount, $0.totals(at: root)!.fileCount) }
        }
        XCTAssertEqual(read().records, base.recordCount)
        let lock = NSLock(), group = DispatchGroup()
        var isRunning = true, seen = Set<Int>()
        DispatchQueue.global(qos: .userInitiated).async(group: group) {
            while lock.withLock({ isRunning }) {
                let state = read()
                XCTAssertEqual(Int64(state.records - 1), state.files)
                lock.withLock { _ = seen.insert(state.records) }
            }
        }
        let snapshot = controller.restore(opened)
        lock.withLock { isRunning = false }
        group.wait()
        let final = base.recordCount + added - removed
        XCTAssertFalse(seen.subtracting([base.recordCount, final]).isEmpty)
        XCTAssertEqual(read().records, final)
        XCTAssertEqual(snapshot.lastEventID, 99)
        let loaded = try reopen()
        controller.withStore {
            XCTAssertTrue($0.records == loaded.records)
            XCTAssertEqual($0.totals, loaded.totals)
        }
    }

    func testAFailedReplayReturnsReadersToTheBase() throws {
        let base = try makeBase()
        try writeLog((1...600).map { .remove(root + "/file-\($0)") } + [.remove(root + "/unknown")], onto: base,
                     records: base.recordCount - 601)
        let opened = try snapshots.open(url, expectedRoot: root)
        let controller = IndexController(rootPath: root, store: opened.store, savedFSEventsUUID: opened.fsEventsUUID)
        let (revision, page) = controller.withPresentationStore { ($0.revision, $0.trackDirectoryPage(at: root)) }
        XCTAssertEqual(controller.restore(opened).lastEventID, 0)
        // What a search during the replay leaves behind.
        opened.store.insert(record("passing-1", fileID: 90_000))
        XCTAssertEqual(opened.store.activeNameSearch("passing").results.count, 1)
        opened.store.discardInvalidDelta(returningTo: try MappedBinaryBase(url: url))
        XCTAssertEqual(opened.store.activeNameSearch("passing").results.count, 0)
        XCTAssertEqual(opened.store.activeNameSearch("passing-1").results.count, 0)
        controller.withPresentationStore { store in
            XCTAssertGreaterThan(store.revision, revision)
            XCTAssertNil(store.directoryRowChanges(at: root, since: page), "A page outlived the discarded replay")
            XCTAssertEqual(store.lastEventID, 0)
            XCTAssertTrue(store.records == base.records)
            XCTAssertEqual(store.totals, base.totals)
        }
    }

    func testSnapshotRecoveryDiagnosticsExplainFallbackWithoutPaths() throws {
        let base = try makeBase()
        let recorder = try DiagnosticsRecorder(url: directory.appendingPathComponent("recovery.jsonl"))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        func failures() throws -> [DiagnosticsEvent] {
            recorder.flush()
            let text = try String(contentsOf: recorder.url, encoding: .utf8)
            XCTAssertFalse(text.contains("private-name"))
            XCTAssertFalse(text.contains(directory.lastPathComponent))
            return try text.split(separator: "\n").map {
                try decoder.decode(DiagnosticsEvent.self, from: Data($0.utf8))
            }.filter { $0.category == "snapshot_restore_failed" }
        }
        func load() throws -> IndexSnapshot {
            try snapshots.load(from: url, expectedRoot: root, diagnostics: recorder)
        }
        XCTAssertEqual(try load().lastEventID, 45)
        XCTAssertTrue(try failures().isEmpty)
        let header = try MappedBinaryBase(url: url).header
        func write(_ ops: [IndexStore.SaveChanges.Mutation]) throws {
            let checkpoint = SnapshotDelta(baseHeader: header, mutations: ops, eventID: 99, calibrationDate: nil,
                                           savedAt: Date(), coverage: base.coverage, recordCount: base.recordCount)
            XCTAssertTrue(try PendingDelta(checkpoint).write(beside: url))
        }
        try write([.remove(root + "/file-1"), .remove(root + "/private-name")])
        let fallback = try load()
        XCTAssertEqual(fallback.lastEventID, 0)
        XCTAssertNotNil(fallback.store.record(at: root + "/file-1"))
        let failed = try XCTUnwrap(failures().last)
        XCTAssertEqual(failed.eventID, 45)
        XCTAssertEqual(failed.details["deltaEventID"], "99")
        XCTAssertEqual(failed.details["stage"], "delta")
        XCTAssertEqual(failed.details["fallback"], "baseAndRescan")
        XCTAssertEqual(failed.details["reason"], "mutationFailed")
        XCTAssertEqual(failed.details["mutationIndex"], "1")
        XCTAssertEqual(failed.details["operation"], "remove")
        try write([.remove(root + "/file-1")])
        XCTAssertEqual(try load().lastEventID, 0)
        var bytes = try Data(contentsOf: sidecar)
        bytes[40] ^= 1
        try bytes.write(to: sidecar)
        XCTAssertEqual(try load().lastEventID, 0)
        try bytes.prefix(12).write(to: sidecar)
        XCTAssertEqual(try load().lastEventID, 0)
        try Data("private-name".utf8).write(to: url, options: .atomic)
        XCTAssertThrowsError(try load())
        let events = try failures()
        XCTAssertEqual(events.last?.details["stage"], "base")
        XCTAssertEqual(events.compactMap { $0.details["reason"] },
                       ["mutationFailed", "recordCountMismatch", "checksumMismatch", "invalidEnvelope", "invalidFormat"])
    }

    func testInterruptedCorruptAndStaleDelta() throws {
        let store = try makeBase()
        let c = controller(store)
        XCTAssertTrue(store.remove(at: root + "/file-1"))
        store.setLastEventID(60)
        c.stop()
        let valid = try Data(contentsOf: sidecar)
        let temp = directory.appendingPathComponent(".index.shidx.delta.\(UUID().uuidString).tmp")
        try valid.prefix(24).write(to: temp)
        XCTAssertNil(try reopen().record(at: root + "/file-1"))
        try valid.prefix(24).write(to: sidecar)
        let fallback = try reopen()
        XCTAssertNotNil(fallback.record(at: root + "/file-1"))
        XCTAssertEqual(fallback.lastEventID, 0)
        let baseStore = try makeBase()
        let invalidReplay = SnapshotDelta(baseHeader: try MappedBinaryBase(url: url).header,
                                          mutations: [.remove(root + "/file-1"), .remove(root + "/absent")],
                                          eventID: 99, calibrationDate: nil, savedAt: Date(),
                                          coverage: baseStore.coverage, recordCount: store.recordCount)
        XCTAssertTrue(try PendingDelta(invalidReplay).write(beside: url))
        let pristine = try reopen()
        XCTAssertNotNil(pristine.record(at: root + "/file-1"))
        XCTAssertEqual(pristine.lastEventID, 0)
        try valid.write(to: sidecar)
        let otherGeneration = try reopen()
        XCTAssertEqual(otherGeneration.lastEventID, 45)
        XCTAssertNotNil(otherGeneration.record(at: root + "/file-1"))
    }

    func testAuthenticateHeaderAndCompressedPayload() throws {
        _ = try makeBase()
        let bytes = try Data(contentsOf: url)
        for offset in [40, 92, 97, 130, bytes.count - 1] {
            var corrupted = bytes
            corrupted[offset] ^= 1
            try corrupted.write(to: url, options: .atomic)
            XCTAssertThrowsError(try snapshots.load(from: url), "offset \(offset)")
        }
        try bytes.dropLast().write(to: url, options: .atomic)
        XCTAssertThrowsError(try snapshots.load(from: url))
        try bytes.write(to: url, options: .atomic)
        XCTAssertEqual(try reopen().recordCount, 11001)
    }

    func testBackgroundIndexReuseMatchesDiskOrderAndIsolatesLaterChanges() throws {
        let first = record("first", fileID: 42, links: 2)
        let last = record("last", fileID: 42, links: 2)
        let live = IndexStore(rootPath: root, records: [record("", directory: true), first, last])
        try snapshots.save(snapshots.makeSnapshot(from: live, fsEventsUUID: volume), to: url)
        XCTAssertTrue(live.apply(record("first", fileID: 42, bytes: 77, links: 2)))
        XCTAssertEqual(live.identityToPath[first.identity], first.path)
        XCTAssertTrue(live.insert(record("folder", fileID: 2, directory: true)))
        XCTAssertTrue(live.insert(record("folder/nested", fileID: 3)))
        let frozen = snapshots.makeFrozenSnapshot(from: live, fsEventsUUID: volume)
        XCTAssertTrue(live.insert(record("folder/tail", fileID: 4)))
        let result = try snapshots.write(frozen, to: url, background: true)
        XCTAssertNotNil(result.indexes)
        let prepared = IndexStore(backgroundSave: result)
        let reopened = try reopen()
        XCTAssertEqual(prepared.identityToPath[first.identity], last.path)
        XCTAssertEqual(prepared.identityToPath, reopened.identityToPath)
        XCTAssertEqual(prepared.children, reopened.children)
        XCTAssertEqual(prepared.records, reopened.records)
        XCTAssertEqual(prepared.totals, reopened.totals)
        XCTAssertTrue(prepared.remove(at: root + "/folder/nested"))
        XCTAssertNotNil(live.record(at: root + "/folder/nested"))
        XCTAssertNotNil(live.record(at: root + "/folder/tail"))
        XCTAssertEqual(live.identityToPath[first.identity], first.path)
        XCTAssertEqual(IndexStore(backgroundSave: result).records, reopened.records)
    }

    func testBackgroundSaveRebuildsIdentitiesForAnUnindexedScanBatch() throws {
        let store = try makeBase(count: 64)
        let added = root + "/new-from-scan"
        try Data([1, 2, 3]).write(to: URL(fileURLWithPath: added))
        let scanner = DirectoryScanner()
        let item = try XCTUnwrap(scanner.metadata(at: added))
        _ = try scanner.scan(root: root, onRoot: { _ in }) { batch, _ in
            _ = store.appendInitialIndexedBatch(batch, parent: store.rootID, indexIdentities: false)
        }
        XCTAssertNotNil(store.record(at: added))
        XCTAssertNil(store.identityToPath[item.identity])
        let frozen = snapshots.makeFrozenSnapshot(from: store, fsEventsUUID: volume)
        let result = try snapshots.write(frozen, to: url, background: true)
        XCTAssertNil(result.indexes)
        let prepared = IndexStore(backgroundSave: result)
        XCTAssertEqual(prepared.identityToPath[item.identity], added)
        XCTAssertEqual(prepared.identityToPath, try reopen().identityToPath)
    }

    func testBackgroundIndexReuseRejectsRemappedReorderedAndReplacedRows() throws {
        for change in 0..<3 {
            let live = try makeBase(count: 64)
            let first = root + "/file-1"
            switch change {
            case 0: XCTAssertTrue(live.remove(at: first))
            case 1: XCTAssertTrue(live.apply(record("moved", fileID: 11)))
            default: XCTAssertTrue(live.apply(record("file-1", fileID: 10_001)))
            }
            let frozen = snapshots.makeFrozenSnapshot(from: live, fsEventsUUID: volume)
            let result = try snapshots.write(frozen, to: url, background: true)
            XCTAssertNil(result.indexes)
            let prepared = IndexStore(backgroundSave: result)
            let reopened = try reopen()
            XCTAssertEqual(prepared.identityToPath, reopened.identityToPath)
            XCTAssertEqual(prepared.children, reopened.children)
            XCTAssertEqual(prepared.records, live.records)
            XCTAssertEqual(prepared.totals, live.totals)
        }
    }

    func testBackgroundRewritesKeepEveryChangedColumnAndPairedValues() throws {
        let store = try makeBase()
        let old = try XCTUnwrap(store.record(at: root + "/file-1"))
        let changed = FileMetadata(
            path: old.path, identity: old.identity, physicalDeviceID: 3, kind: old.kind,
            logicalSize: 123, allocatedSize: 8192, dataAllocatedSize: old.dataAllocatedSize,
            linkCount: 2, cloneID: 3421, cloneReferenceCount: 3, flags: 128, extendedFlags: 2,
            modificationSeconds: 5678, modificationNanoseconds: 90
        )
        XCTAssertTrue(store.apply(changed))
        let frozen = snapshots.makeFrozenSnapshot(from: store, fsEventsUUID: volume)
        XCTAssertTrue(store.apply(old))
        let result = try snapshots.write(frozen, to: url, background: true)
        let prepared = IndexStore(backgroundSave: result)
        XCTAssertEqual(prepared.record(at: old.path), changed)
        XCTAssertEqual(try reopen().record(at: old.path), changed)
        XCTAssertEqual(prepared.totals, frozen.store.totals)
        XCTAssertEqual(store.record(at: old.path), old)

        // A changed reference with an unchanged paired value must still
        // produce the new XOR word. Other cold columns can be copied as-is.
        let replacement = FileMetadata(
            path: old.path, identity: FileIdentity(deviceID: old.identity.deviceID, fileID: 100_000),
            physicalDeviceID: changed.physicalDeviceID, kind: changed.kind,
            logicalSize: changed.logicalSize, allocatedSize: changed.allocatedSize,
            dataAllocatedSize: 2048, linkCount: changed.linkCount, cloneID: changed.cloneID,
            cloneReferenceCount: changed.cloneReferenceCount, flags: changed.flags,
            extendedFlags: changed.extendedFlags, modificationSeconds: changed.modificationSeconds,
            modificationNanoseconds: changed.modificationNanoseconds
        )
        XCTAssertTrue(prepared.apply(replacement))
        try snapshots.save(snapshots.makeSnapshot(from: prepared, fsEventsUUID: volume), to: url)
        let restored = try reopen()
        XCTAssertEqual(restored.record(at: old.path), replacement)
        XCTAssertEqual(restored.totals, prepared.totals)
    }

    func testOnlyCachedIdenticalDecodedBytesCanReuseAnEncodedBlock() throws {
        _ = try makeBase()
        let previous = try MappedBinaryBase(url: url)
        let column = BinaryColumn.logicalSizes
        var sizes = [UInt64](repeating: 1, count: column.blockBytes / column.stride)
        func copied(_ values: [UInt64]) -> Bool {
            var written = 0
            let hit = values.withUnsafeBytes { bytes in
                previous.copyCachedBlock(column, at: 0, matching: bytes) { written = $0.count }
            }
            XCTAssertEqual(hit, written > 4)
            return hit
        }
        XCTAssertFalse(copied(sizes))
        XCTAssertEqual(previous.value(column, 1, as: UInt64.self), 1)
        XCTAssertTrue(copied(sizes))
        XCTAssertFalse(copied(Array(sizes.dropLast())))
        sizes[sizes.count - 1] = 2
        XCTAssertFalse(copied(sizes))
    }

    func testRapidPrunedBranchesContributeOnlyToTheirOwnRemainder() throws {
        let names = ["up", "down", "small", "nested", "nested/deep", "denied", "offset"]
        let dirs = names.enumerated().map { record("x/" + $1, fileID: UInt64(10 + $0), directory: true) }
        let changes: [Int64] = [200, -200, 55, 0, 45, 10, -10]
        let files = dirs.enumerated().map { record("x/" + names[$0.offset] + "/file", fileID: UInt64(30 + $0.offset), bytes: 7) }
        let store = IndexStore(rootPath: root, records: [record("", directory: true), record("x", fileID: 2, directory: true)] + dirs + files)
        store.recordScanCoverage(excludedPaths: [], issues: [.init(path: root + "/x/denied", code: EACCES)], since: 1)
        let now = Date()
        let history = SpaceActivity(root: root, now: now)
        history.record(Dictionary(uniqueKeysWithValues: zip(files.map(\.path), changes)), source: .live, now: now)
        let window = history.directoryWindow(directory: root, interval: 60, now: now)
        let rows = window.locate(in: store, minimum: 100)
        XCTAssertEqual(rows.mapValues(\.delta), [root + "/x/up": 200, root + "/x/down": -200, root + "/x": 100])
        // The stored parent includes all five unlisted files, including the
        // indexed contribution of the denied branch. No denied child is read.
        XCTAssertEqual(rows[root + "/x"]?.remainingTotals?.allocatedSize, 35)
        XCTAssertEqual(window.locate(in: store, minimum: 100, maxDepth: 2)[root + "/x"]?.remainingTotals,
                       rows[root + "/x"]?.remainingTotals)
        let nested = history.directoryWindow(directory: root + "/x", interval: 60, now: now)
        XCTAssertEqual(nested.locate(in: store, minimum: 100).mapValues(\.delta),
                       [root + "/x/up": 200, root + "/x/down": -200])
    }

    func testRapidMappedRowsReadOverridesAndFollowRenamedAncestors() throws {
        let parent = record("old", fileID: 2, directory: true)
        let child = record("old/sub", fileID: 3, directory: true)
        let file = record("old/sub/file", fileID: 4, bytes: 120)
        let source = IndexStore(rootPath: root, records: [record("", directory: true), parent, child, file])
        try snapshots.save(snapshots.makeSnapshot(from: source, fsEventsUUID: volume), to: url)
        let store = try reopen()
        let now = Date()
        let history = SpaceActivity(root: root, now: now)
        history.record([file.path: 120], source: .live, now: now)
        let window = history.directoryWindow(directory: child.path, interval: 60, now: now)
        for bytes: UInt64 in [120, 300] {
            if bytes == 300 { XCTAssertTrue(store.apply(record("old/sub/file", fileID: 4, bytes: bytes))) }
            XCTAssertEqual(window.locate(in: store, minimum: 0)[child.path]?.remainingTotals?.allocatedSize, Int64(bytes))
            XCTAssertEqual(store.activityDirectoryRows([child.path]).first?.totals?.allocatedSize, Int64(bytes))
        }
        let renamed = record("new", fileID: 2, directory: true)
        XCTAssertTrue(store.move(from: parent.path, to: renamed.path, metadata: renamed))
        XCTAssertTrue(window.locate(in: store, minimum: 0).isEmpty)
        let target = root + "/new/sub"
        let rows = store.activityDirectoryRows([child.path, target])
        XCTAssertEqual(rows.map(\.id), [target])
        XCTAssertEqual(rows.first?.totals?.allocatedSize, 300)
    }

    func testComparedRowsFollowAncestorMoveAndForgetReplacedBase() throws {
        let folder = record("old", fileID: 2, directory: true)
        let files = (1...2300).map { record("old/f\($0)", fileID: UInt64($0 + 10), bytes: UInt64($0)) }
        let store = IndexStore(rootPath: root, records: [record("", directory: true), folder] + files)
        try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: volume), to: url)
        let before = store.revision
        for file in files { XCTAssertTrue(store.apply(file)) }
        XCTAssertEqual(store.revision, before)
        let renamed = record("new", fileID: 2, directory: true)
        XCTAssertTrue(store.move(from: folder.path, to: renamed.path, metadata: renamed))
        let same = record("new/f2300", fileID: 2310, bytes: 2300)
        let moved = store.revision
        XCTAssertTrue(store.apply(same))
        XCTAssertEqual(store.revision, moved)
        let changed = record("new/f2300", fileID: 2310, bytes: 5000)
        let expected = try XCTUnwrap(store.totals(at: root)).allocatedSize + 2700
        XCTAssertTrue(store.apply(changed))
        XCTAssertTrue(store.apply(same))
        XCTAssertTrue(store.apply(changed))
        XCTAssertEqual(store.totals(at: root)?.allocatedSize, expected)
        try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: volume), to: url)
        let saved = store.revision
        XCTAssertTrue(store.apply(changed))
        XCTAssertEqual(store.revision, saved)
        XCTAssertTrue(store.remove(at: changed.path))
        XCTAssertTrue(store.apply(same))
        XCTAssertEqual(store.record(at: same.path), same)
        XCTAssertEqual(store.totals(at: root)?.allocatedSize, expected - 2700)
        XCTAssertEqual(try reopen().record(at: changed.path), changed)
    }

    func testResidentPrefixAcrossAppendMoveIdentityChangeAndShrinkingParentRange() throws {
        let blockRows = BinaryColumn.parents.blockBytes / BinaryColumn.parents.stride
        let store = try makeBase(count: blockRows - 1)
        let original = try Data(contentsOf: url)
        let added = record("added", fileID: 100_000, directory: true)
        XCTAssertTrue(store.apply(added))
        let moved = record("added/name-1", fileID: 11)
        XCTAssertTrue(store.move(from: root + "/file-1", to: moved.path, metadata: moved))
        let replaced = record("file-40000", fileID: 100_001, bytes: 23)
        XCTAssertTrue(store.apply(replaced))
        let saved = try snapshots.write(snapshots.makeFrozenSnapshot(from: store, fsEventsUUID: volume), to: url)
        let prepared = IndexStore(mappedBase: saved.base)
        let reopened = try reopen()
        for result in [prepared, reopened] {
            XCTAssertEqual(result.recordCount, blockRows + 1)
            XCTAssertEqual(result.record(at: moved.path), moved)
            XCTAssertNil(result.record(at: root + "/file-1"))
            XCTAssertEqual(result.record(at: replaced.path), replaced)
            XCTAssertEqual(result.totals(at: root), store.totals(at: root))
            XCTAssertEqual(result.totals(at: added.path)?.fileCount, 1)
        }

        // Retain the exact parent block from the larger snapshot in a smaller
        // one. The moved row now references the first out-of-bounds ID.
        let larger = try Data(contentsOf: url)
        let columns = MappedBinaryBase.storedColumns
        let slot = try XCTUnwrap(columns.firstIndex(of: .parents))
        func parentColumn(_ data: Data) -> (lengthOffset: Int, bytes: Range<Int>) {
            data.withUnsafeBytes { buffer in
                let metadata = [36, 48, 88].reduce(0) { $0 + Int(buffer.loadUnaligned(fromByteOffset: $1, as: UInt32.self)) }
                let index = MappedBinaryBase.headerSize + metadata
                func length(_ i: Int) -> Int { Int(buffer.loadUnaligned(fromByteOffset: index + i * 8, as: UInt64.self)) }
                let start = (0..<slot).reduce(index + columns.count * 8) { $0 + length($1) }
                return (index + slot * 8, start..<(start + length(slot)))
            }
        }
        let from = parentColumn(larger).bytes.lowerBound
        let word = larger.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: from, as: UInt32.self) }
        let length = 4 + Int(word & ~SnapshotBlock.compressedFlag)
        let target = parentColumn(original)
        var damaged = original
        damaged.replaceSubrange(target.bytes, with: larger[from..<(from + length)])
        withUnsafeBytes(of: UInt64(length)) {
            damaged.replaceSubrange(target.lengthOffset..<(target.lengthOffset + 8), with: $0)
        }
        var digest = SHA256()
        digest.update(data: damaged.dropFirst(MappedBinaryBase.headerSize))
        digest.update(data: damaged.prefix(MappedBinaryBase.digestOffset))
        damaged.replaceSubrange(MappedBinaryBase.digestOffset..<MappedBinaryBase.headerSize, with: Data(digest.finalize()))
        let smaller = directory.appendingPathComponent("smaller.shidx")
        try damaged.write(to: smaller)
        XCTAssertThrowsError(try MappedBinaryBase(url: smaller, reusingValidationFrom: saved.base)) { error in
            XCTAssertEqual(error.localizedDescription, "Snapshot parent is out of range")
        }
    }

    func testBlockValidationReuseStillRejectsChangedCompressedBytes() throws {
        _ = try makeBase()
        let previous = try MappedBinaryBase(url: url)
        var damaged = try Data(contentsOf: url)
        let namesBlock = damaged.withUnsafeBytes { bytes in
            let metadataBytes = [36, 48, 88].reduce(0) { $0 + Int(bytes.loadUnaligned(fromByteOffset: $1, as: UInt32.self)) }
            return MappedBinaryBase.headerSize + metadataBytes + MappedBinaryBase.storedColumns.count * 8
        }
        let field = damaged.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: namesBlock, as: UInt32.self) }
        XCTAssertNotEqual(field & SnapshotBlock.compressedFlag, 0)
        let size = Int(field & ~SnapshotBlock.compressedFlag)
        damaged.replaceSubrange((namesBlock + 4)..<(namesBlock + 4 + size), with: Data(count: size))
        var digest = SHA256()
        digest.update(data: damaged.dropFirst(MappedBinaryBase.headerSize))
        digest.update(data: damaged.prefix(MappedBinaryBase.digestOffset))
        damaged.replaceSubrange(MappedBinaryBase.digestOffset..<MappedBinaryBase.headerSize, with: Data(digest.finalize()))
        let changed = directory.appendingPathComponent("changed.shidx")
        try damaged.write(to: changed)

        XCTAssertNoThrow(try MappedBinaryBase(url: url, reusingValidationFrom: previous))
        XCTAssertThrowsError(try MappedBinaryBase(url: changed, reusingValidationFrom: previous)) { error in
            XCTAssertEqual(error.localizedDescription, "Snapshot block could not be decompressed")
        }
    }

    func testRepeatedCompressedBlocksRetainRowReferencesAndRejectDamagedCopy() throws {
        // The stored data-allocated column is XORed with each row's allocated
        // size. Two identical encoded blocks must still use different references.
        let column = BinaryColumn.dataAllocatedSizes
        let rows = column.blockBytes / column.stride
        let files = (1...2 * rows + 5).map { record("item-\($0)", fileID: UInt64($0 + 1), bytes: UInt64($0)) }
        let store = IndexStore(rootPath: root, records: [record("", directory: true)] + files)
        try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: volume), to: url)
        let previous = try MappedBinaryBase(url: url)
        for i in [1, rows + 1, rows - 1, 2 * rows, 2 * rows + 5] {
            XCTAssertEqual(previous.value(column, UInt32(i), as: UInt64.self), UInt64(i))
        }

        var damaged = try Data(contentsOf: url)
        let columns = MappedBinaryBase.storedColumns
        let slot = try XCTUnwrap(columns.firstIndex(of: column))
        let first = damaged.withUnsafeBytes { bytes in
            let metadata = [36, 48, 88].reduce(0) { $0 + Int(bytes.loadUnaligned(fromByteOffset: $1, as: UInt32.self)) }
            let directory = MappedBinaryBase.headerSize + metadata
            var position = directory + columns.count * 8
            for i in 0..<slot { position += Int(bytes.loadUnaligned(fromByteOffset: directory + i * 8, as: UInt64.self)) }
            return position
        }
        let field = damaged.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: first, as: UInt32.self) }
        XCTAssertNotEqual(field & SnapshotBlock.compressedFlag, 0)
        let length = Int(field & ~SnapshotBlock.compressedFlag)
        let second = first + 4 + length
        XCTAssertEqual(damaged[first..<second], damaged[second..<(second + 4 + length)])
        damaged.replaceSubrange((second + 4)..<(second + 4 + length), with: Data(repeating: 0xff, count: length))
        var digest = SHA256()
        digest.update(data: damaged.dropFirst(MappedBinaryBase.headerSize))
        digest.update(data: damaged.prefix(MappedBinaryBase.digestOffset))
        damaged.replaceSubrange(MappedBinaryBase.digestOffset..<MappedBinaryBase.headerSize, with: Data(digest.finalize()))
        let changed = directory.appendingPathComponent("changed.shidx")
        try damaged.write(to: changed)
        XCTAssertThrowsError(try MappedBinaryBase(url: changed, reusingValidationFrom: previous)) { error in
            XCTAssertEqual(error.localizedDescription, "Snapshot block could not be decompressed")
        }
    }

    func testJournalOverflowAndBackgroundSave() throws {
        let store = try makeBase()
        let c = controller(store, interval: 0.1)
        let watched = directory.appendingPathComponent("root/added-on-disk")
        try Data([1]).write(to: watched)
        c.process([FileSystemEvent(path: watched.path, flags: 0x100, eventID: 70)])
        let deadline = Date().addingTimeInterval(5)
        while c.currentStatus().completedSaveCount == 0 && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertGreaterThan(c.currentStatus().completedSaveCount, 0)
        XCTAssertNotNil(try reopen().record(at: watched.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecar.path))
        c.withStore { current in
            for index in 0..<16_385 {
                XCTAssertTrue(current.insert(record("survivor-\(index)", fileID: UInt64(33_001 + index))))
            }
        }
        c.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
        XCTAssertEqual(try reopen().records, store.records)
    }

    func testTransientFileChurnKeepsIncrementalCheckpoint() throws {
        let store = try makeBase()
        let base = try Data(contentsOf: url)
        let c = controller(store)
        let interim = record("in-earlier-checkpoint", fileID: 34_999)
        XCTAssertTrue(store.insert(interim))
        XCTAssertTrue(try XCTUnwrap(store.freezeCheckpointDelta(volumeUUID: volume)).write(beside: url))
        XCTAssertEqual(try reopen().record(at: interim.path), interim)
        XCTAssertTrue(store.remove(at: interim.path))
        for index in 0..<9_000 {
            let item = record("temporary-\(index)", fileID: UInt64(35_000 + index))
            XCTAssertTrue(store.insert(item))
            XCTAssertTrue(store.apply(record(item.name, fileID: item.identity.fileID, bytes: 7)))
            if index == 4_000 { XCTAssertTrue(store.apply(record("", bytes: 2, directory: true))) }
            XCTAssertTrue(store.remove(at: item.path))
        }
        // Carry a rename and an in-flight creation across the checkpoint.
        let original = record("still-here", fileID: 50_000)
        let moved = record("renamed", fileID: 50_000)
        XCTAssertTrue(store.insert(original))
        XCTAssertTrue(store.move(from: original.path, to: moved.path, metadata: moved))
        let alias = record("existing-identity", fileID: 11)
        XCTAssertTrue(store.insert(alias))
        XCTAssertTrue(store.remove(at: alias.path))
        XCTAssertTrue(store.insert(record("still-temporary", fileID: 50_001)))
        store.setLastEventID(120)
        try c.stopForTermination()

        XCTAssertEqual(try Data(contentsOf: url), base)
        XCTAssertEqual(try SnapshotDeltaLog.read(beside: url)?.frames.map(\.mutations.count), [1, 4])
        let restored = try reopen()
        XCTAssertNil(restored.record(at: interim.path))
        XCTAssertEqual(restored.records, store.records)
        XCTAssertEqual(restored.totals, store.totals)
        XCTAssertEqual(restored.lastEventID, 120)
    }

    func testDirectoryUpdatesCompactOnlyInCheckpointWithoutCrossingStructuralChanges() throws {
        let store = try makeBase()
        let base = try Data(contentsOf: url)
        let controller = controller(store)
        let folder = record("folder", fileID: 20000, directory: true)
        XCTAssertTrue(store.apply(folder))
        let temporary = record("temporary", fileID: 20001)
        XCTAssertTrue(store.apply(temporary))
        XCTAssertTrue(store.apply(record("folder", fileID: 20000, bytes: 2, directory: true)))
        XCTAssertTrue(store.remove(at: temporary.path))
        // A directory update after the removed insert must not use an old index.
        for n in 3...17000 {
            XCTAssertTrue(store.apply(record("folder", fileID: 20000, bytes: UInt64(n), directory: true)))
        }
        let moved = record("renamed", fileID: 20000, bytes: 17001, directory: true)
        XCTAssertTrue(store.move(from: folder.path, to: moved.path, metadata: moved))
        let replacement = record("folder", fileID: 20002, bytes: 17002, directory: true)
        XCTAssertTrue(store.apply(replacement))
        XCTAssertTrue(store.apply(record("renamed", fileID: 20000, bytes: 17003, directory: true)))
        store.setLastEventID(250)
        try controller.stopForTermination()
        XCTAssertEqual(try Data(contentsOf: url), base)
        let delta = try XCTUnwrap(SnapshotDeltaLog.read(beside: url)).last
        XCTAssertLessThanOrEqual(delta.mutations.count, 6)
        let restored = try reopen()
        XCTAssertTrue(restored.records == store.records)
        XCTAssertEqual(restored.totals, store.totals)
        XCTAssertEqual(restored.lastEventID, 250)
        XCTAssertEqual(restored.record(at: folder.path), replacement)
    }

    func testCheckpointMergesRepeatedFileUpdatesBetweenStructuralChanges() throws {
        let store = try makeBase()
        let base = try Data(contentsOf: url)
        let controller = controller(store)

        for size in 2...8_300 {
            XCTAssertTrue(store.apply(record("file-1", fileID: 11, bytes: UInt64(size))))
            XCTAssertTrue(store.apply(record("file-2", fileID: 12, bytes: UInt64(size + 1))))
            if size == 4_000 { XCTAssertTrue(store.apply(record("", bytes: 2, directory: true))) }
        }
        XCTAssertTrue(store.move(from: root + "/file-1", to: root + "/renamed", metadata: record("renamed", fileID: 11, bytes: 8_300)))
        XCTAssertTrue(store.apply(record("renamed", fileID: 11, bytes: 32)))
        XCTAssertTrue(store.apply(record("file-2", fileID: 12, bytes: 64)))
        XCTAssertTrue(store.apply(record("renamed", fileID: 11, bytes: 128)))
        store.setLastEventID(110)
        try controller.stopForTermination()

        XCTAssertEqual(try Data(contentsOf: url), base)
        let delta = try XCTUnwrap(SnapshotDeltaLog.read(beside: url)).last
        XCTAssertEqual(delta.mutations.count, 3)
        let restored = try reopen()
        XCTAssertEqual(restored.records, store.records)
        XCTAssertEqual(restored.totals, store.totals)
        XCTAssertEqual(restored.lastEventID, 110)
    }

    func testFullSavePublishesReplayedUpdatesButKeepsFrozenDiskCursor() throws {
        try checkReplay(updateCount: 64, full: true)
    }

    func testReloadPublishesReplayedUpdatesButKeepsFrozenDiskCursor() throws {
        try checkReplay(updateCount: 64, full: false)
    }

    func testBackgroundSaveSealsCoalescedUpdatesAtBothReplayBoundaries() throws {
        let live = try makeBase()
        let target = try reopen()
        let journal = live.beginSaveChanges(limit: 5, coalesceUpdates: true)
        func update(_ bytes: UInt64) {
            XCTAssertTrue(live.apply(record("file-1", fileID: 11, bytes: bytes)))
        }
        for bytes in 2...17_000 { update(UInt64(bytes)) }
        XCTAssertTrue(journal.isValid)
        XCTAssertEqual(journal.count, 1)
        var first = try XCTUnwrap(live.prepareSaveReplay(onto: target, changes: journal))
        update(17_001)
        update(17_002)
        first.run()
        XCTAssertEqual(target.record(at: root + "/file-1")?.logicalSize, 17_000)
        var second = try XCTUnwrap(live.prepareSaveReplay(onto: target, changes: journal, after: first))
        XCTAssertEqual(second.count, 2)
        update(17_003)
        second.run()
        XCTAssertEqual(target.record(at: root + "/file-1")?.logicalSize, 17_002)
        XCTAssertTrue(live.remove(at: root + "/file-1"))
        XCTAssertTrue(live.insert(record("file-1", fileID: 90_001, bytes: 51)))
        XCTAssertEqual(journal.count, 5)
        let final = live.records
        let totals = live.totals
        XCTAssertTrue(live.installSavedBase(target, changes: journal, replayed: second))
        XCTAssertTrue(live.records == final)
        XCTAssertEqual(live.totals, totals)
    }

    func testBackgroundCheckpointReportsOverflowWithoutPublishingStaleData() throws {
        try checkOverflow(full: true)
    }

    func testReloadReportsOverflowWithoutPublishingStaleData() throws {
        try checkOverflow(full: false)
    }

    private func checkOverflow(full: Bool) throws {
        let live = try makeBase()
        let log = directory.appendingPathComponent("save-overflow.jsonl")
        let recorder = try DiagnosticsRecorder(url: log)
        let controller = IndexController(rootPath: root, store: live, savedFSEventsUUID: volume, diagnostics: recorder)
        defer { controller.stop() }
        try withCheckpointDirectoryLock(url) {
            controller.withStore {
                XCTAssertTrue($0.insert(record("trigger", fileID: 100_000)))
                if full { exceedLog($0) }
                $0.setLastEventID(61)
            }
            controller.configurePersistence(at: url, options: PersistenceOptions(interval: 3600, overlayLimit: 1))
            let deadline = Date().addingTimeInterval(5)
            while !controller.currentStatus().isSaving && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
            XCTAssertTrue(controller.currentStatus().isSaving)
            controller.withStore { store in
                // Repeated structural mutations must not be folded together.
                let row = record("transient", fileID: 100_001)
                for _ in 0..<8192 {
                    XCTAssertTrue(store.insert(row))
                    XCTAssertTrue(store.remove(at: row.path))
                }
                XCTAssertTrue(store.insert(row))
                store.setLastEventID(75)
            }
        }
        let deadline = Date().addingTimeInterval(10)
        while controller.currentStatus().isSaving && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertFalse(controller.currentStatus().isSaving)
        recorder.flush()
        let entries = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
        let save = try XCTUnwrap(entries.first { $0.contains("\"category\":\"\(full ? "save" : "overlay_reload")\"") })
        XCTAssertTrue(save.contains("\"installReason\":\"journalOverflow\""))
        XCTAssertTrue(save.contains("\"installed\":\"false\""))
        XCTAssertTrue(save.contains("\"journalWork\":\"16385\""))
        XCTAssertEqual(save.contains("\"fullReason\":\"changeLimit\""), full)
        XCTAssertEqual(try reopen().lastEventID, 61)
        controller.withStore {
            XCTAssertEqual($0.lastEventID, 75)
            XCTAssertNotNil($0.record(at: root + "/transient"))
        }
        try controller.flushCheckpoint()
        let restored = try reopen()
        XCTAssertEqual(restored.lastEventID, 75)
        XCTAssertNotNil(restored.record(at: root + "/transient"))
    }

    func testSingleChangeAlsoReplaysOffTheIndexQueue() throws {
        try checkReplay(updateCount: 1, full: true)
        try checkReplay(updateCount: 1, full: false)
    }

    private func checkReplay(updateCount: Int, full: Bool) throws {
        let store = try makeBase(varied: true)
        let base = try Data(contentsOf: url)
        let lastPath = root + "/file-\(updateCount)"
        let log = directory.appendingPathComponent("background-replay-\(full).jsonl")
        let recorder = try DiagnosticsRecorder(url: log)
        let controller = IndexController(rootPath: root, store: store, savedFSEventsUUID: volume, diagnostics: recorder)
        defer { controller.stop() }
        try withCheckpointDirectoryLock(url) {
            controller.withStore { live in
                for i in 1...256 {
                    XCTAssertTrue(live.insert(record("new-\(i)", fileID: UInt64(30000 + i))))
                }
                if full { exceedLog(live) }
                // Leaves the log well below the overlay that asks for a reload.
                for i in 0..<1_000 {
                    XCTAssertTrue(live.insert(record("temporary", fileID: UInt64(40_000 + i))))
                    XCTAssertTrue(live.remove(at: root + "/temporary"))
                }
                live.setLastEventID(70)
            }
            controller.configurePersistence(at: url, options: PersistenceOptions(interval: 3600, overlayLimit: 1_000))
            let deadline = Date().addingTimeInterval(5)
            while !controller.currentStatus().isSaving && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
            XCTAssertTrue(controller.currentStatus().isSaving)
            controller.withStore { live in
                for i in 1...updateCount {
                    XCTAssertTrue(live.apply(record("file-\(i)", fileID: UInt64(10 + i), bytes: 43)))
                }
                live.setLastEventID(105)
            }
        }
        let deadline = Date().addingTimeInterval(10)
        while controller.currentStatus().isSaving && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertFalse(controller.currentStatus().isSaving)
        recorder.flush()
        let entries = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
        let save = try XCTUnwrap(entries.first { $0.contains("\"category\":\"\(full ? "save" : "overlay_reload")\"") })
        XCTAssertEqual(try Data(contentsOf: url) == base, !full)
        XCTAssertTrue(save.contains("\"backgroundReplayCount\":\"\(updateCount)\""))
        XCTAssertTrue(save.contains("\"installed\":\"true\""))
        XCTAssertTrue(save.contains("\"installReason\":\"installed\""))
        XCTAssertEqual(controller.currentStatus().checkpointEventID, 70)
        XCTAssertEqual(try reopen().lastEventID, 70)
        XCTAssertEqual(try reopen().record(at: lastPath)?.logicalSize, 1)
        controller.withStore { live in
            XCTAssertEqual(live.lastEventID, 105)
            XCTAssertEqual(live.record(at: lastPath)?.logicalSize, 43)
        }
        try controller.flushCheckpoint()
        let resumed = try reopen()
        XCTAssertEqual(resumed.lastEventID, 105)
        XCTAssertEqual(resumed.records, controller.withStore { $0.records })
        XCTAssertEqual(resumed.totals, controller.withStore { $0.totals })
    }

    func testTerminalStopReusesFullSaveAndKeepsTrailingChanges() throws {
        for trailing in [false, true] {
            let store = try makeBase()
            let log = directory.appendingPathComponent("quit-\(trailing).jsonl")
            let recorder = try DiagnosticsRecorder(url: log)
            let c = IndexController(rootPath: root, store: store, savedFSEventsUUID: volume, diagnostics: recorder)
            let fresh = record("quit-\(trailing)", fileID: 98999)
            let completed = expectation(description: "Terminal checkpoint")
            // Hold publication until both the background write and the stop
            // have started. The final mutations come after the save froze its input.
            try withCheckpointDirectoryLock(url) {
                c.withStore { store in
                    XCTAssertTrue(store.insert(fresh))
                    exceedLog(store)
                    store.setLastEventID(70)
                }
                c.configurePersistence(at: url, options: PersistenceOptions(interval: 0.1, overlayLimit: 1))
                let deadline = Date().addingTimeInterval(5)
                while !c.currentStatus().isSaving && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
                XCTAssertTrue(c.currentStatus().isSaving)
                if trailing {
                    c.withStore { store in
                        XCTAssertTrue(store.insert(record("last", fileID: 99000, bytes: 77)))
                        XCTAssertTrue(store.remove(at: root + "/file-1"))
                        store.setLastEventID(71)
                    }
                }
                DispatchQueue.global().async {
                    do { try c.stopForTermination() }
                    catch { XCTFail("Terminal checkpoint failed: \(error)") }
                    completed.fulfill()
                }
                let stopDeadline = Date().addingTimeInterval(5)
                while Date() < stopDeadline {
                    if (try? String(contentsOf: log, encoding: .utf8))?.contains("\"stop_begin\"") == true { break }
                    Thread.sleep(forTimeInterval: 0.01)
                }
                XCTAssertEqual((try? String(contentsOf: log, encoding: .utf8))?.contains("\"stop_begin\""), true)
            }
            wait(for: [completed], timeout: 10)
            recorder.flush()
            let saved = try reopen()
            XCTAssertNotNil(saved.record(at: fresh.path))
            XCTAssertEqual(saved.lastEventID, trailing ? 71 : 70)
            XCTAssertEqual(saved.record(at: root + "/last")?.logicalSize, trailing ? 77 : nil)
            XCTAssertEqual(saved.record(at: root + "/file-1") == nil, trailing)
            XCTAssertEqual(FileManager.default.fileExists(atPath: sidecar.path), trailing)
            XCTAssertEqual(c.currentStatus().completedSaveCount, trailing ? 2 : 1)
        }
    }

    func testMappedSearchMergesRenamesDeletesAndAppends() throws {
        let store = try makeBase()
        XCTAssertTrue(store.move(from: root + "/file-11", to: root + "/plain", metadata: record("plain", fileID: 21)))
        XCTAssertTrue(store.move(from: root + "/file-12", to: root + "/HiT-one", metadata: record("HiT-one", fileID: 22)))
        XCTAssertTrue(store.insert(record("hit-TWO", fileID: 22000)))
        XCTAssertTrue(store.remove(at: root + "/file-13"))
        XCTAssertTrue(store.apply(record("file-14", fileID: 24, bytes: 999)))
        for query in ["HIT", "file-11", "FILE-13", "file-14"] {
            let expected = store.records.values.filter { $0.name.range(of: query, options: .caseInsensitive) != nil }
                .map(\.path).sorted().prefix(100)
            XCTAssertEqual(store.search(query).map(\.id), Array(expected))
            XCTAssertEqual(store.activeNameSearch(query).results.map(\.id), Array(expected))
        }
        XCTAssertEqual(store.search("FILE-14", minimumAllocatedSize: 999).map(\.id), [root + "/file-14"])
    }

    func testConcurrentFullWritersReturnTheirOwnInodes() throws {
        let stores = (0..<12).map { i in
            IndexStore(rootPath: root, records: [record("", directory: true), record("writer-\(i)")])
        }
        let volumeID = volume
        DispatchQueue.concurrentPerform(iterations: stores.count) { i in
            do {
                let result = try snapshots.write(snapshots.makeSnapshot(from: stores[i], fsEventsUUID: volumeID), to: url)
                XCTAssertNotNil(IndexStore(mappedBase: result.base).record(at: root + "/writer-\(i)"))
            } catch {
                XCTFail("writer \(i): \(error)")
            }
        }
    }

    func testTempExclusionsOnlyMatchAnExcludedDestination() {
        let scanner = DirectoryScanner(excludedPaths: [url.path, sidecar.path])
        let token = UUID().uuidString
        for name in ["index.shidx", "index.shidx.delta"] {
            XCTAssertTrue(scanner.isExcluded(directory.appendingPathComponent(".\(name).\(token).tmp").path))
        }
        XCTAssertFalse(scanner.isExcluded(directory.appendingPathComponent(".notes.\(token).tmp").path))
        XCTAssertFalse(scanner.isExcluded(directory.appendingPathComponent(".index.shidx.personal.tmp").path))
    }
}

extension SnapshotDeltaTests {
    func testSearchNarrowingUsesCompleteSetAndInvalidatesOnMutationAndRebase() throws {
        let store = try makeBase()
        func check(_ query: String, _ expectedStrategy: String, line: UInt = #line) throws {
            let result = try XCTUnwrap(store.activeNameSearch(query, isCancelled: { false }), line: line)
            XCTAssertEqual(result.strategy, expectedStrategy, line: line)
            XCTAssertEqual(result.results, store.search(query), line: line)
        }
        try check("file-", "full")
        // The initial lexical page ends before file-9. All matches must
        // still be available when the newly typed character excludes it.
        try check("file-9", "completePrefix")
        try check("file-99", "completePrefix")
        try check("file-99", "repeat")
        try check("file-", "full")
        try check("file-1", "pagePrefix")
        XCTAssertTrue(store.insert(record("file-xy", fileID: 44000)))
        try check("file-xy", "full")
        try check("file-", "full")
        try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: volume), to: url)
        try check("file-xy", "full")
        try check("fi", "full")
        var checks = 0
        XCTAssertNil(store.activeNameSearch("missing", isCancelled: { checks += 1; return checks >= 3 }))
        try check("fi", "repeat")
    }

    func testOrderedPageAndBudgetFallbackMatchIndependentSortedPaths() throws {
        let nested = ["A", "A/a-child", "A-1", "A.2", "A0", "éA", "A/中A", "A/e\u{301}A"]
        let small = [record("", directory: true)] + nested.enumerated().map { index, path in
            record(path, fileID: UInt64(index+10), directory: index == 0)
        }
        let store = IndexStore(rootPath: root, records: small)
        let result = try XCTUnwrap(store.activeNameSearch("a", isCancelled: { false }))
        XCTAssertEqual(result.strategy, "pathOrder")
        XCTAssertEqual(result.results, store.search("a"))
        XCTAssertEqual(store.activeNameSearch("中").results, store.search("中"))
        XCTAssertTrue(IndexStore(rootPath: root).activeNameSearch("a").results.isEmpty)

        let items = (0..<32_770).map { record("a-\($0)", fileID: UInt64($0+10)) }
        let wide = IndexStore(rootPath: root, records: [record("", directory: true)] + items)
        let page = try XCTUnwrap(wide.activeNameSearch("a", isCancelled: { false }))
        XCTAssertEqual(page.strategy, "full")
        XCTAssertEqual(page.results.map(\.id), Array(items.map(\.path).sorted().prefix(100)))
    }


}

extension SnapshotDeltaTests {
    func testOverflowingCompleteCandidatesCannotHideLaterNarrowMatches() throws {
        var rows = (0..<65_537).map { record("needle-\($0)", fileID: UInt64($0 + 10)) }
        let only = record("needle-tail", fileID: 90000)
        rows.append(only)
        let store = IndexStore(rootPath: root, records: [record("", directory: true)] + rows)
        XCTAssertTrue(store.activeNameSearch("needle-").scannedIndex)
        let narrowed = try XCTUnwrap(store.activeNameSearch("needle-tail", isCancelled: { false }))
        XCTAssertEqual(narrowed.strategy, "full")
        XCTAssertEqual(narrowed.results.map(\.metadata), [only])
    }
}

extension SnapshotDeltaTests {
    func testAccentCandidatesAgreeWithFoundationBeforeAndAfterMappingAndEdits() throws {
        let accents = (0xC0...0xFF).compactMap(UnicodeScalar.init).map(String.init).filter {
            $0.decomposedStringWithCanonicalMapping.unicodeScalars.count > 1
        }
        let names = ["plain-e", "old-file", "KELVIN", "strasse", "file", "i", "s"] +
            accents.enumerated().map { "base-\($0.offset)-\($0.element)" }
        let store = IndexStore(rootPath: root, records: [record("", directory: true)] +
            names.enumerated().map { record($0.element, fileID: UInt64($0.offset + 10)) })
        let queries = accents + accents.map(\.decomposedStringWithCanonicalMapping) + ["K", "ß", "ﬁ", "ſ", "İ", "Å", "e\u{301}-x"]
        func checkQueries() {
            let records = Array(store.records.values)
            for query in queries {
                let expected = records.filter { $0.name.range(of: query, options: .caseInsensitive) != nil }.map(\.path).sorted()
                XCTAssertEqual(store.activeNameSearch(query).results.map(\.id), expected, String(reflecting: query))
            }
        }
        checkQueries()
        try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: volume), to: url)
        XCTAssertGreaterThan(store.mappedByteCount, 0)
        XCTAssertTrue(store.move(from: root + "/old-file", to: root + "/É-x", metadata: record("É-x", fileID: 11)))
        XCTAssertTrue(store.remove(at: root + "/base-0-À"))
        XCTAssertTrue(store.insert(record("new-e\u{301}-x", fileID: 1000)))
        checkQueries()
    }

    func testHanCandidatesStillUseFoundationMatchingAcrossBaseAndOverlay() throws {
        let names = ["abc", "AbC中文", "中文.txt", "量", "\u{FA19}", "石中", "Kelvin"]
        let store = IndexStore(rootPath: root, records: [record("", directory: true)] +
            names.enumerated().map { record($0.element, fileID: UInt64($0.offset + 10)) })
        try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: volume), to: url)
        XCTAssertTrue(store.move(from: root + "/abc", to: root + "/新中文", metadata: record("新中文", fileID: 10)))
        XCTAssertTrue(store.remove(at: root + "/中文.txt"))
        XCTAssertTrue(store.insert(record("ABC中国", fileID: 100)))
        for query in ["中", "中文", "abc中", "神", "K", "不存在"] {
            let expected = store.records.values.filter { $0.name.range(of: query, options: .caseInsensitive) != nil }
                .map(\.path).sorted()
            XCTAssertEqual(store.activeNameSearch(query).results.map(\.id), expected, query)
        }
    }
}

extension SnapshotDeltaTests {
    private func checkpoint(_ store: IndexStore, eventID: UInt64) throws -> Bool {
        store.setLastEventID(eventID)
        return try XCTUnwrap(store.freezeCheckpointDelta(volumeUUID: volume)).write(beside: url)
    }

    private func matches(_ store: IndexStore, line: UInt = #line) throws {
        let restored = try reopen()
        XCTAssertTrue(restored.records == store.records, line: line)
        XCTAssertEqual(restored.totals, store.totals, line: line)
        XCTAssertEqual(restored.lastEventID, store.lastEventID, line: line)
    }

    func testEachCheckpointAppendsOnlyItsOwnChanges() throws {
        let store = try makeBase()
        for index in 0..<200 {
            XCTAssertTrue(store.insert(record("early-\(index)", fileID: UInt64(50_000 + index))))
        }
        XCTAssertTrue(try checkpoint(store, eventID: 60))
        let first = try Data(contentsOf: sidecar)
        XCTAssertTrue(store.remove(at: root + "/early-7"))
        XCTAssertTrue(store.move(from: root + "/early-8", to: root + "/renamed", metadata: record("renamed", fileID: 50_008)))
        XCTAssertTrue(try checkpoint(store, eventID: 61))
        XCTAssertTrue(try checkpoint(store, eventID: 62))
        let all = try Data(contentsOf: sidecar)
        XCTAssertEqual(all.prefix(first.count), first)
        XCTAssertLessThan(all.count - first.count, 4_096)
        XCTAssertEqual(try SnapshotDeltaLog.read(beside: url)?.frames.map(\.mutations.count), [200, 2, 0])
        try matches(store)

        // A reopened index continues the same file.
        let resumed = try reopen()
        XCTAssertTrue(resumed.insert(record("after-restart", fileID: 70_000)))
        XCTAssertTrue(try checkpoint(resumed, eventID: 63))
        XCTAssertEqual(try Data(contentsOf: sidecar).prefix(all.count), all)
        XCTAssertEqual(try SnapshotDeltaLog.read(beside: url)?.frames.last?.mutations.count, 1)
        try matches(resumed)
    }

    func testInterruptedAppendFallsBackToThePreviousCheckpoint() throws {
        let store = try makeBase()
        XCTAssertTrue(store.remove(at: root + "/file-1"))
        XCTAssertTrue(try checkpoint(store, eventID: 60))
        let first = try Data(contentsOf: sidecar)
        XCTAssertTrue(store.remove(at: root + "/file-2"))
        XCTAssertTrue(try checkpoint(store, eventID: 61))
        let both = try Data(contentsOf: sidecar)
        var flipped = both
        flipped[both.count - 1] ^= 1
        let torn = [both.prefix(first.count + 3), both.prefix(first.count + 40), both.dropLast(),
                    first + Data(count: 500), first + Data(repeating: 0xFF, count: 60), flipped]
        for bytes in torn {
            try Data(bytes).write(to: sidecar)
            let log = try DiagnosticsRecorder(url: directory.appendingPathComponent("torn.jsonl"))
            let restored = try snapshots.load(from: url, expectedRoot: root, diagnostics: log).store
            log.flush()
            XCTAssertTrue(try String(contentsOf: log.url, encoding: .utf8).contains("snapshot_delta_tail_discarded"))
            XCTAssertEqual(restored.lastEventID, 60)
            XCTAssertNil(restored.record(at: root + "/file-1"))
            XCTAssertNotNil(restored.record(at: root + "/file-2"))
            XCTAssertTrue(restored.remove(at: root + "/file-3"))
            XCTAssertTrue(try checkpoint(restored, eventID: 62))
            XCTAssertEqual(try SnapshotDeltaLog.read(beside: url)?.discardedBytes, 0)
            XCTAssertEqual(try Data(contentsOf: sidecar).prefix(first.count), first)
            try matches(restored)

            // A failed append cuts the damaged tail off without adding a frame.
            try Data(bytes).write(to: sidecar)
            let retried = try reopen()
            let handle = try FileHandle(forWritingTo: sidecar)
            try handle.truncate(atOffset: UInt64(first.count))
            try handle.close()
            XCTAssertTrue(retried.remove(at: root + "/file-4"))
            XCTAssertTrue(try checkpoint(retried, eventID: 63))
            try matches(retried)
        }
    }

    func testMovesAndHardLinksSpanCheckpoints() throws {
        let store = try makeBase()
        XCTAssertTrue(store.insert(record("folder", fileID: 60_000, directory: true)))
        for index in 0..<40 { XCTAssertTrue(store.insert(record("folder/\(index)", fileID: UInt64(60_001 + index)))) }
        XCTAssertTrue(store.insert(record("folder/link-a", fileID: 61_000, bytes: 9, links: 2)))
        XCTAssertTrue(try checkpoint(store, eventID: 60))
        XCTAssertTrue(store.insert(record("link-b", fileID: 61_000, bytes: 9, links: 2)))
        XCTAssertTrue(store.move(from: root + "/folder", to: root + "/moved",
                                 metadata: record("moved", fileID: 60_000, directory: true)))
        XCTAssertTrue(try checkpoint(store, eventID: 61))
        try matches(store)
        XCTAssertTrue(store.remove(at: root + "/moved/link-a"))
        XCTAssertTrue(store.apply(record("link-b", fileID: 61_000, bytes: 9)))
        XCTAssertTrue(store.remove(at: root + "/moved"))
        XCTAssertTrue(try checkpoint(store, eventID: 62))
        XCTAssertEqual(try SnapshotDeltaLog.read(beside: url)?.frames.count, 3)
        try matches(store)
    }

    func testChangingTheDestinationNeverExtendsTheWrongLog() throws {
        let store = try makeBase()
        let c = controller(store)
        let other = directory.appendingPathComponent("other.shidx")
        for (index, destination) in [url, other, url, other].enumerated() {
            XCTAssertTrue(c.withStore { $0.remove(at: root + "/file-\(2 * index + 1)") })
            try c.saveSnapshot(to: destination)
            XCTAssertTrue(c.withStore { $0.remove(at: root + "/file-\(2 * index + 2)") })
            try c.flushCheckpoint()
            let restored = try snapshots.store(from: snapshots.load(from: destination, expectedRoot: root))
            XCTAssertTrue(restored.records == store.records)
            XCTAssertEqual(restored.totals, store.totals)
        }
        c.stop()
    }

    func testRejectedAppendKeepsChangesForTheNextCheckpoint() throws {
        let store = try makeBase()
        XCTAssertTrue(store.remove(at: root + "/file-1"))
        XCTAssertTrue(try checkpoint(store, eventID: 60))
        let first = try Data(contentsOf: sidecar)

        // Freeze without writing, as when preserving history fails first.
        XCTAssertTrue(store.apply(record("file-2", fileID: 12, bytes: 5)))
        XCTAssertNotNil(store.freezeCheckpointDelta(volumeUUID: volume))
        XCTAssertTrue(store.apply(record("file-2", fileID: 12, bytes: 6)))
        XCTAssertTrue(store.insert(record("later", fileID: 80_000)))
        XCTAssertTrue(try checkpoint(store, eventID: 61))
        XCTAssertEqual(try SnapshotDeltaLog.read(beside: url)?.last.mutations.count, 2)
        try matches(store)

        // Another writer's file must not be extended.
        let valid = try Data(contentsOf: sidecar)
        try first.write(to: sidecar, options: .atomic)
        XCTAssertTrue(store.remove(at: root + "/file-4"))
        XCTAssertFalse(try checkpoint(store, eventID: 62))
        XCTAssertEqual(try Data(contentsOf: sidecar), first)
        try FileManager.default.removeItem(at: sidecar)
        XCTAssertFalse(try checkpoint(store, eventID: 62))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
        try valid.write(to: sidecar)
        try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: volume), to: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
        XCTAssertTrue(store.remove(at: root + "/file-5"))
        XCTAssertTrue(try checkpoint(store, eventID: 63))
        try matches(store)
    }

    func testLogWorkAcrossCheckpointsAndRestartsRequiresAFullSave() throws {
        // Removing a directory costs as much work as it has entries.
        let sizes = ["first": 9_000, "second": 7_382, "last": 1]
        var rows = [record("", directory: true)]
        for (index, (name, count)) in sizes.sorted(by: { $0.key < $1.key }).enumerated() {
            rows.append(record(name, fileID: UInt64(2 + index), directory: true))
            for item in 0..<count { rows.append(record("\(name)/\(item)", fileID: UInt64(20_000 * (index + 1) + item))) }
        }
        let store = IndexStore(rootPath: root, records: rows, lastEventID: 45)
        try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: volume), to: url)
        XCTAssertTrue(store.remove(at: root + "/first"))
        XCTAssertTrue(try checkpoint(store, eventID: 60))
        let resumed = try reopen()
        XCTAssertTrue(resumed.remove(at: root + "/second"))
        XCTAssertTrue(try checkpoint(resumed, eventID: 61))
        try matches(resumed)
        let again = try reopen()
        XCTAssertNotNil(again.freezeCheckpointDelta(volumeUUID: volume))
        XCTAssertTrue(again.remove(at: root + "/last/0"))
        XCTAssertNil(again.freezeCheckpointDelta(volumeUUID: volume))
        XCTAssertEqual(IndexStore.checkpointWorkLimit(records: 1_000), 16_384)
        XCTAssertEqual(IndexStore.checkpointWorkLimit(records: 8_000_000), 200_000)
        XCTAssertEqual(IndexStore.overlayLimit(records: 1_000), 100_000)
        XCTAssertEqual(IndexStore.overlayLimit(records: 8_000_000), 400_000)
    }

    func testCumulativeFormatIsReadAndReplacedByTheNextCheckpoint() throws {
        let store = try makeBase()
        let reference = try reopen()
        XCTAssertTrue(reference.remove(at: root + "/file-1"))
        XCTAssertTrue(reference.insert(record("old-format", fileID: 90_000)))
        let previous = SnapshotDelta(baseHeader: try MappedBinaryBase(url: url).header,
                                     mutations: [.remove(root + "/file-1"), .insert(record("old-format", fileID: 90_000))],
                                     eventID: 77, calibrationDate: nil, savedAt: Date(),
                                     coverage: store.coverage, recordCount: reference.recordCount)
        let payload = try JSONEncoder().encode(previous)
        try (Data("SHDELTA1".utf8) + Data(SHA256.hash(data: payload)) + payload).write(to: sidecar)
        let restored = try reopen()
        XCTAssertEqual(restored.lastEventID, 77)
        XCTAssertTrue(restored.records == reference.records)
        XCTAssertTrue(restored.remove(at: root + "/file-2"))
        XCTAssertTrue(try checkpoint(restored, eventID: 78))
        XCTAssertEqual(try Data(contentsOf: sidecar).prefix(8), Data("SHDELTA2".utf8))
        XCTAssertEqual(try SnapshotDeltaLog.read(beside: url)?.frames.map(\.mutations.count), [3])
        try matches(restored)
    }

    func testStopDuringAnAppendDoesNotRepeatOrLoseChanges() throws {
        for (index, (termination, trailing)) in [(false, false), (false, true), (true, false), (true, true)].enumerated()
            .flatMap({ [$0, ($0.offset + 4, $0.element)] }) {
            let store = try makeBase()
            let c = controller(store, interval: 0.1)
            try? FileManager.default.removeItem(at: sidecar)
            let stopped = expectation(description: "Stopped")
            try withCheckpointDirectoryLock(url) {
                c.withStore { store in
                    XCTAssertTrue(store.insert(record("in-flight", fileID: 95_000)))
                    store.setLastEventID(70)
                }
                // The stop also has to leave a reload behind that follows the append.
                c.configurePersistence(at: url, options: PersistenceOptions(interval: 0.1, overlayLimit: index < 4 ? nil : 1))
                let deadline = Date().addingTimeInterval(5)
                while !c.currentStatus().isSaving && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
                XCTAssertTrue(c.currentStatus().isSaving)
                if trailing {
                    c.withStore { store in
                        XCTAssertTrue(store.remove(at: root + "/in-flight"))
                        store.setLastEventID(71)
                    }
                }
                DispatchQueue.global().async {
                    do { if termination { try c.stopForTermination() } else { c.stop() } }
                    catch { XCTFail("Stop failed: \(error)") }
                    stopped.fulfill()
                }
            }
            wait(for: [stopped], timeout: 10)
            let counts = try XCTUnwrap(SnapshotDeltaLog.read(beside: url)).frames.map(\.mutations.count).filter { $0 > 0 }
            XCTAssertEqual(counts, trailing ? [1, 1] : [1])
            XCTAssertEqual(try reopen().lastEventID, trailing ? 71 : 70)
            try matches(store)
        }
    }

    private func settle(_ c: IndexController, until done: () -> Bool, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(20)
        while !done() || c.currentStatus().isSaving, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertTrue(done(), line: line)
    }

    private func diagnosed(_ log: URL, _ category: String) throws -> [[String: String]] {
        try String(contentsOf: log, encoding: .utf8).split(separator: "\n").compactMap {
            let entry = try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
            return entry?["category"] as? String == category ? entry?["details"] as? [String: String] : nil
        }
    }

    /// Temporary files cost memory, never another copy of the base.
    func testTemporaryFilesNeverRewriteTheBase() throws {
        let store = try makeBase(varied: true)
        let base = try Data(contentsOf: url)
        let expected = store.records
        let log = directory.appendingPathComponent("churn.jsonl")
        let recorder = try DiagnosticsRecorder(url: log)
        let c = IndexController(rootPath: root, store: store, savedFSEventsUUID: volume, diagnostics: recorder)
        defer { c.stop() }
        let rounds = 20
        for round in 1...rounds {
            c.withStore { store in
                for index in 0..<2_500 {
                    let item = record("temporary-\(index)", fileID: UInt64(300_000 + round * 10_000 + index))
                    XCTAssertTrue(store.insert(item))
                    XCTAssertTrue(store.remove(at: item.path))
                }
                store.setLastEventID(UInt64(100 + round))
            }
            XCTAssertGreaterThan(c.withStore { $0.overlayMutationCount }, 2_000)
            // The rows are not on disk, so no event may check them.
            c.configurePersistence(at: url, options: PersistenceOptions(interval: 3600, overlayLimit: 2_000))
            settle(c, until: { c.withStore { $0.overlayMutationCount } < 100 })
        }
        XCTAssertEqual(try Data(contentsOf: url), base)
        XCTAssertTrue(c.withStore { $0.records } == expected)
        try matches(store)
        recorder.flush()
        let saves = try diagnosed(log, "save")
        XCTAssertFalse(saves.contains { $0["format"] == "full" })
        let bytes = saves.compactMap { $0["bytes"].flatMap(Int.init) }
        XCTAssertEqual(bytes.count, saves.count)
        XCTAssertEqual(bytes.reduce(0, +), try Data(contentsOf: sidecar).count)
        XCTAssertLessThan(bytes.reduce(0, +), rounds * 1_024)
        XCTAssertGreaterThanOrEqual(try diagnosed(log, "overlay_reload").filter { $0["installed"] == "true" }.count, rounds)
    }

    /// Quick incremental saves are the routine case and must not be lost
    /// when busy hours rotate the detailed log away.
    func testIncrementalSavesStayInThePreservedLog() throws {
        let store = try makeBase()
        let log = directory.appendingPathComponent("monitor.jsonl")
        let recorder = DiagnosticsRecorder(rotatingAt: log, limitBytes: 1, enabled: true, preserveIncidents: true)
        let c = IndexController(rootPath: root, store: store, savedFSEventsUUID: volume, diagnostics: recorder)
        c.configurePersistence(at: url, options: PersistenceOptions(interval: 3600))
        for index in 0..<3 {
            c.withStore { XCTAssertTrue($0.insert(record("kept-\(index)", fileID: UInt64(60_000 + index)))) }
            try c.flushCheckpoint()
        }
        c.stop()
        recorder.flush()
        let kept = try diagnosed(directory.appendingPathComponent("incidents-monitor.jsonl"), "save")
        XCTAssertEqual(kept.prefix(3).map { $0["format"] }, Array(repeating: "delta", count: 3))
    }

    func testLogThatFillsTheOverlayRewritesTheBaseInsteadOfReloadingAgain() throws {
        let store = try makeBase(varied: true)
        let log = directory.appendingPathComponent("floor.jsonl")
        let recorder = try DiagnosticsRecorder(url: log)
        let c = IndexController(rootPath: root, store: store, savedFSEventsUUID: volume, diagnostics: recorder)
        defer { c.stop() }
        c.withStore { store in
            for index in 0..<400 { XCTAssertTrue(store.insert(record("kept-\(index)", fileID: UInt64(60_000 + index)))) }
        }
        c.configurePersistence(at: url, options: PersistenceOptions(interval: 3600, overlayLimit: 300))
        settle(c, until: { c.withStore { $0.overlayMutationCount } == 0 })
        recorder.flush()
        XCTAssertEqual(try diagnosed(log, "save").map { $0["format"] }, ["delta", "full"])
        XCTAssertEqual(try diagnosed(log, "save").last?["fullReason"], "overlayLimit")
        XCTAssertEqual(try diagnosed(log, "overlay_reload").count, 1)
        try matches(store)
    }

    func testUnreadableLogIsReplacedByAFullSave() throws {
        let store = try makeBase()
        XCTAssertTrue(store.insert(record("first", fileID: 60_000)))
        XCTAssertTrue(try checkpoint(store, eventID: 60))
        // Appending still works, only reading the log back does not.
        XCTAssertEqual(chmod(sidecar.path, 0o200), 0)
        let log = directory.appendingPathComponent("unreadable.jsonl")
        let recorder = try DiagnosticsRecorder(url: log)
        let c = IndexController(rootPath: root, store: store, savedFSEventsUUID: volume, diagnostics: recorder)
        defer { c.stop() }
        c.withStore { store in
            XCTAssertTrue(store.insert(record("second", fileID: 60_001)))
            store.setLastEventID(61)
        }
        c.configurePersistence(at: url, options: PersistenceOptions(interval: 3600, overlayLimit: 1))
        settle(c, until: { c.withStore { $0.overlayMutationCount } == 0 })
        recorder.flush()
        XCTAssertEqual(try diagnosed(log, "overlay_reload").map { $0["installReason"] }, ["reloadFailed"])
        XCTAssertEqual(try diagnosed(log, "save").map { $0["format"] }, ["delta", "full"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
        try matches(store)
    }

    func testReloadIgnoresALogThatHasMovedOn() throws {
        let store = try makeBase()
        XCTAssertTrue(store.insert(record("first", fileID: 60_000)))
        let frozen = try XCTUnwrap(store.freezeCheckpointDelta(volumeUUID: volume))
        XCTAssertTrue(try frozen.write(beside: url))
        let base = try XCTUnwrap(store.base)
        XCTAssertNotNil(try IndexStore.reload(frozen.delta, onto: base, beside: url))
        XCTAssertTrue(store.insert(record("second", fileID: 60_001)))
        XCTAssertTrue(try checkpoint(store, eventID: 61))
        XCTAssertNil(try IndexStore.reload(frozen.delta, onto: base, beside: url))
        try FileManager.default.removeItem(at: sidecar)
        XCTAssertNil(try IndexStore.reload(frozen.delta, onto: base, beside: url))
    }

    /// A reload takes far longer than the append before it, so a stop or an
    /// explicit save is likely to interrupt it.
    func testInterruptedReloadStillRecordsTheAppend() throws {
        for (index, interrupt) in [{ $0.stop() }, { try? $0.flushCheckpoint() }, { try? $0.stopForTermination() }]
            .enumerated() as EnumeratedSequence<[(IndexController) -> Void]> {
            let store = try makeBase(varied: true)
            try? FileManager.default.removeItem(at: sidecar)
            let log = directory.appendingPathComponent("interrupted-\(index).jsonl")
            let recorder = try DiagnosticsRecorder(url: log)
            let c = IndexController(rootPath: root, store: store, savedFSEventsUUID: volume, diagnostics: recorder)
            let done = expectation(description: "Interrupted")
            try withCheckpointDirectoryLock(url) {
                c.withStore { store in
                    for index in 0..<200 { XCTAssertTrue(store.insert(record("new-\(index)", fileID: UInt64(60_000 + index)))) }
                    store.setLastEventID(70)
                }
                c.configurePersistence(at: url, options: PersistenceOptions(interval: 3600, overlayLimit: 200))
                XCTAssertTrue(c.currentStatus().isSaving)
                // Queued ahead of anything the worker sends after its append.
                DispatchQueue.global().async { interrupt(c); done.fulfill() }
                Thread.sleep(forTimeInterval: 0.2)
            }
            wait(for: [done], timeout: 10)
            settle(c, until: { !c.currentStatus().isSaving })
            c.stop()
            recorder.flush()
            let saves = try diagnosed(log, "save")
            XCTAssertEqual(saves.first?["changes"], "200", "\(index)")
            XCTAssertEqual(saves.compactMap { $0["bytes"].flatMap(Int.init) }.reduce(0, +), try Data(contentsOf: sidecar).count, "\(index)")
            XCTAssertEqual(saves.count, try XCTUnwrap(SnapshotDeltaLog.read(beside: url)).frameCount, "\(index)")
            try matches(store)
        }
    }
}

extension SnapshotDeltaTests {
    func testLowSpaceDoesNotTruncatePublishedDeltaOrAdvanceCursor() throws {
        let store = try makeBase()
        let original = try Data(contentsOf: url)
        let owner = controller(store)
        XCTAssertTrue(store.apply(record("file-1", fileID: 11, bytes: 700)))
        store.setLastEventID(110)
        try owner.stopForTermination()
        let good = try Data(contentsOf: sidecar)
        let next = try reopen()
        XCTAssertTrue(next.apply(record("file-2", fileID: 12, bytes: 900)))
        next.setLastEventID(111)
        let pending = try XCTUnwrap(next.freezeCheckpointDelta(volumeUUID: volume))
        XCTAssertThrowsError(try pending.write(beside: url, space: .init { _ in CheckpointSpace.reserve })) {
            XCTAssertEqual(CheckpointIssue($0), .lowSpace)
        }
        XCTAssertNil(pending.written)
        XCTAssertEqual(try Data(contentsOf: sidecar), good)
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(try reopen().lastEventID, 110)
        XCTAssertTrue(try pending.write(beside: url))
        let restored = try reopen()
        XCTAssertEqual(restored.lastEventID, 111)
        XCTAssertEqual(restored.record(at: root + "/file-2")?.allocatedSize, 900)
    }
}
