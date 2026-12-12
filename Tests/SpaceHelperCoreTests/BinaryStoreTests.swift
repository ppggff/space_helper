import XCTest
@testable import SpaceHelperCore

final class BinaryStoreTests: XCTestCase {
    private var temporaryDirectory: URL!
    private let scanner = DirectoryScanner()
    private let snapshots = SnapshotStore()

    override func setUpWithError() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("space-helper-binary-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
    }

    func testAdoptingReplacementReleasesSourceAndPreservesIdentityLookup() throws {
        let root = try XCTUnwrap(temporaryDirectory)
        let old = root.appendingPathComponent("old")
        let moved = root.appendingPathComponent("moved")
        try Data("file".utf8).write(to: old)
        let replacement = IndexStore(rootPath: root.path, records: try scanner.scan(root: root.path).records)
        let live = IndexStore(rootPath: root.path)
        live.takeContents(from: replacement, discardingSource: true)
        XCTAssertEqual(replacement.recordCount, 0)
        XCTAssertEqual(live.recordCount, 2)

        try FileManager.default.moveItem(at: old, to: moved)
        let changed = try XCTUnwrap(scanner.metadata(at: moved.path))
        XCTAssertTrue(live.apply(changed))
        XCTAssertNil(live.record(at: old.path))
        XCTAssertEqual(live.record(at: moved.path), changed)
        XCTAssertEqual(live.recordCount, 2)
    }

    func testColumnWritesKeepRowsAcrossAFullBlockAndTail() throws {
        let root = try XCTUnwrap(temporaryDirectory).path
        let rootRecord = try XCTUnwrap(scanner.metadata(at: root))
        let files = (0..<32_769).map { offset in
            let path = PathRules.join(root, "row-\(offset)")
            let id = FileIdentity(deviceID: rootRecord.identity.deviceID, fileID: (1 << 55) + UInt64(offset))
            return FileMetadata(path: path, name: "row-\(offset)", identity: id,
                                physicalDeviceID: rootRecord.physicalDeviceID, kind: .file,
                                logicalSize: UInt64(offset), allocatedSize: UInt64(offset) * 512,
                                dataAllocatedSize: UInt64(offset) * 256, linkCount: 1, cloneID: nil,
                                cloneReferenceCount: 0, flags: 0, extendedFlags: 0,
                                modificationSeconds: -Int64(offset), modificationNanoseconds: 0)
        }
        let store = IndexStore(rootPath: root, records: [rootRecord] + files)
        let snapshot = temporaryDirectory.appendingPathComponent("column-blocks.shidx")
        try writeBinary(snapshots.makeSnapshot(from: store, fsEventsUUID: nil), to: snapshot)
        let reopened = snapshots.store(from: try snapshots.load(from: snapshot))
        XCTAssertEqual(reopened.records, store.records)
        XCTAssertEqual(reopened.totals, store.totals)

        let original = files[16]
        let movedPath = PathRules.join(root, "renamed-row")
        XCTAssertTrue(store.move(from: original.path, to: movedPath,
                                 metadata: original.replacing(path: movedPath, name: "renamed-row")))
        XCTAssertEqual(store.denseSnapshotLayout()?.packedNames, false)
        let renamed = temporaryDirectory.appendingPathComponent("renamed-blocks.shidx")
        try writeBinary(snapshots.makeSnapshot(from: store, fsEventsUUID: nil), to: renamed)
        let reopenedAfterMove = snapshots.store(from: try snapshots.load(from: renamed))
        XCTAssertEqual(reopenedAfterMove.records, store.records)
        XCTAssertEqual(reopenedAfterMove.totals, store.totals)

        let appended = temporaryDirectory.appendingPathComponent("appended")
        try Data([1, 2, 3]).write(to: appended)
        XCTAssertTrue(reopened.apply(try XCTUnwrap(scanner.metadata(at: appended.path))))
        XCTAssertTrue(reopened.move(from: original.path, to: movedPath,
                                    metadata: original.replacing(path: movedPath, name: "renamed-row")))
        let updated = temporaryDirectory.appendingPathComponent("updated-blocks.shidx")
        try writeBinary(snapshots.makeSnapshot(from: reopened, fsEventsUUID: nil), to: updated)
        let updatedStore = snapshots.store(from: try snapshots.load(from: updated))
        XCTAssertEqual(updatedStore.records, reopened.records)
        XCTAssertEqual(updatedStore.totals, reopened.totals)

        XCTAssertTrue(reopened.remove(at: files[8_191].path))
        let compacted = temporaryDirectory.appendingPathComponent("compacted-blocks.shidx")
        try writeBinary(snapshots.makeSnapshot(from: reopened, fsEventsUUID: nil), to: compacted)
        let reloaded = snapshots.store(from: try snapshots.load(from: compacted))
        XCTAssertEqual(reloaded.records, reopened.records)
        XCTAssertEqual(reloaded.totals, reopened.totals)
    }

    func testDirectoryPageTracksMovesAndDescendantTotalsAcrossMappedAncestorRename() throws {
        let root = try XCTUnwrap(temporaryDirectory)
        let group = root.appendingPathComponent("group")
        let view = group.appendingPathComponent("view")
        let branch = view.appendingPathComponent("branch")
        try FileManager.default.createDirectory(at: branch, withIntermediateDirectories: true)
        let initial = IndexStore(rootPath: root.path, records: try scanner.scan(root: root.path).records)
        let base = root.deletingLastPathComponent().appendingPathComponent("browse-\(UUID().uuidString).shidx")
        defer { try? FileManager.default.removeItem(at: base) }
        try snapshots.save(snapshots.makeSnapshot(from: initial, fsEventsUUID: nil), to: base)
        let store = snapshots.store(from: try snapshots.load(from: base))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: branch.path)
        XCTAssertTrue(store.apply(try XCTUnwrap(scanner.metadata(at: branch.path))))
        let beforeMove = store.trackDirectoryPage(at: view.path)
        let moved = root.appendingPathComponent("moved")
        try FileManager.default.moveItem(at: group, to: moved)
        XCTAssertTrue(store.apply(try XCTUnwrap(scanner.metadata(at: moved.path))))
        XCTAssertNil(store.directoryRowChanges(at: view.path, since: beforeMove))

        let dir = moved.appendingPathComponent("view")
        let nested = dir.appendingPathComponent("branch/file")
        let token = store.trackDirectoryPage(at: dir.path)
        try Data([1, 2, 3]).write(to: nested)
        XCTAssertTrue(store.apply(try XCTUnwrap(scanner.metadata(at: nested.path))))
        let delta = try XCTUnwrap(store.directoryRowChanges(at: dir.path, since: token))
        XCTAssertEqual(delta.paths, [nested.deletingLastPathComponent().path])
        XCTAssertEqual(delta.rows, store.directoryContents(at: dir.path))
        XCTAssertEqual(delta.rows.first?.totals?.logicalSize, 3)

        let next = store.trackDirectoryPage(at: dir.path)
        XCTAssertNil(store.directoryRowChanges(at: dir.path, since: token))
        let top = dir.appendingPathComponent("renamed")
        try FileManager.default.moveItem(at: nested, to: top)
        XCTAssertTrue(store.apply(try XCTUnwrap(scanner.metadata(at: top.path))))
        let changed = try XCTUnwrap(store.directoryRowChanges(at: dir.path, since: next))
        XCTAssertEqual(changed.paths, [nested.deletingLastPathComponent().path, top.path])
        XCTAssertEqual(changed.rows.sorted { $0.id < $1.id }, store.directoryContents(at: dir.path).sorted { $0.id < $1.id })
        XCTAssertNil(store.directoryRowChanges(at: root.path, since: next))
        try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: nil), to: base)
        let remapped = snapshots.store(from: try snapshots.load(from: base))
        XCTAssertTrue(store.installSavedBase(remapped))
        XCTAssertNil(store.directoryRowChanges(at: dir.path, since: next))
        let replaced = store.trackDirectoryPage(at: dir.path)
        store.replaceAll(try scanner.scan(root: root.path).records)
        XCTAssertNil(store.directoryRowChanges(at: dir.path, since: replaced))
    }

    func testDirectoryPageFallsBackForLargeChangesAndSeparatesMissingRows() throws {
        let root = try XCTUnwrap(temporaryDirectory)
        let store = IndexStore(rootPath: root.path, records: try scanner.scan(root: root.path).records)
        let baseline = store.trackDirectoryPage(at: root.path)
        for i in 0..<33 {
            let file = root.appendingPathComponent("item-\(i)")
            try Data().write(to: file)
            XCTAssertTrue(store.apply(try XCTUnwrap(scanner.metadata(at: file.path))))
        }
        XCTAssertNil(store.directoryRowChanges(at: root.path, since: baseline))
        let token = store.trackDirectoryPage(at: root.path)
        let removed = root.appendingPathComponent("item-0")
        XCTAssertTrue(store.remove(at: removed.path))
        let delta = try XCTUnwrap(store.directoryRowChanges(at: root.path, since: token))
        XCTAssertEqual(delta.paths, [removed.path])
        XCTAssertTrue(delta.rows.isEmpty)
        let record = try XCTUnwrap(scanner.metadata(at: removed.path))
        for _ in 0..<64 {
            XCTAssertTrue(store.insert(record))
            XCTAssertTrue(store.remove(at: removed.path))
        }
        XCTAssertNil(store.directoryRowChanges(at: root.path, since: token))
    }

    func testDeferredListingValidityFollowsBothEndsOfAStoreMove() throws {
        let root = try XCTUnwrap(temporaryDirectory)
        let a = root.appendingPathComponent("a"), b = root.appendingPathComponent("b")
        let c = root.appendingPathComponent("c")
        for dir in [a, b, c] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        let old = a.appendingPathComponent("file"), new = b.appendingPathComponent("file")
        try Data([1]).write(to: old)
        let store = IndexStore(rootPath: root.path, records: try scanner.scan(root: root.path).records)
        store.trackDeferredDirectories([a.path, b.path, c.path])
        try FileManager.default.moveItem(at: old, to: new)
        XCTAssertTrue(store.apply(try XCTUnwrap(scanner.metadata(at: new.path))))
        XCTAssertEqual(store.cleanDeferredDirectories, [c.path])
        store.replaceAll(try scanner.scan(root: root.path).records)
        XCTAssertTrue(store.cleanDeferredDirectories.isEmpty)
    }

    func testActiveSearchMaintainsLexicalPageAcrossMutationsAndRebase() throws {
        let root = try XCTUnwrap(temporaryDirectory)
        let group = root.appendingPathComponent("z")
        try FileManager.default.createDirectory(at: group, withIntermediateDirectories: true)
        for i in 0..<220 {
            try Data().write(to: root.appendingPathComponent(String(format: "Hit-%03d", i)))
        }
        let child = group.appendingPathComponent("HiT-中文")
        try Data().write(to: child)
        let store = IndexStore(rootPath: root.path, records: try scanner.scan(root: root.path).records)
        let snapshot = root.deletingLastPathComponent().appendingPathComponent("page-\(UUID().uuidString).shidx")
        defer { try? FileManager.default.removeItem(at: snapshot) }
        try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: nil), to: snapshot)

        func check(_ query: String, full: Bool, line: UInt = #line) {
            let result = store.activeNameSearch(query)
            XCTAssertEqual(result.scannedIndex, full, line: line)
            XCTAssertEqual(result.results, store.search(query, limit: 100), line: line)
        }
        check("hit", full: true)
        let added = root.appendingPathComponent("0-hit")
        try Data().write(to: added)
        XCTAssertTrue(store.apply(try XCTUnwrap(scanner.metadata(at: added.path))))
        check("hit", full: false)
        XCTAssertEqual(store.activeNameSearch("hit").results.first?.id, added.path)
        for i in 0..<5 { XCTAssertTrue(store.remove(at: root.appendingPathComponent(String(format: "Hit-%03d", i)).path)) }
        check("hit", full: false)
        try Data("changed".utf8).write(to: child)
        XCTAssertTrue(store.apply(try XCTUnwrap(scanner.metadata(at: child.path))))
        let moved = root.appendingPathComponent("00")
        try FileManager.default.moveItem(at: group, to: moved)
        XCTAssertTrue(store.apply(try XCTUnwrap(scanner.metadata(at: moved.path))))
        check("hit", full: true)
        XCTAssertTrue(store.activeNameSearch("hit").results.contains { $0.id == moved.appendingPathComponent(child.lastPathComponent).path && $0.metadata.logicalSize == 7 })
        check("中文", full: true)
        let newChild = moved.appendingPathComponent(child.lastPathComponent)
        XCTAssertEqual(store.activeNameSearch("中文").results.first?.id, newChild.path)
        try FileManager.default.moveItem(at: newChild, to: moved.appendingPathComponent("other"))
        XCTAssertTrue(store.apply(try XCTUnwrap(scanner.metadata(at: moved.appendingPathComponent("other").path))))
        check("中文", full: false)
        XCTAssertTrue(store.activeNameSearch("中文").results.isEmpty)
        check("hit", full: true)
        for i in 5..<115 { XCTAssertTrue(store.remove(at: root.appendingPathComponent(String(format: "Hit-%03d", i)).path)) }
        check("hit", full: true)
        try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: nil), to: snapshot)
        check("hit", full: false)
    }

    func testSaveReplaysChangesInOrderAndTransfersPendingSearchCandidates() throws {
        let root = try XCTUnwrap(temporaryDirectory)
        let directory = root.appendingPathComponent("old")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let item = directory.appendingPathComponent("find-me")
        let removed = root.appendingPathComponent("find-deleted")
        try Data([1]).write(to: item)
        try Data([2]).write(to: removed)
        let store = IndexStore(rootPath: root.path, records: try scanner.scan(root: root.path).records)
        let url = root.deletingLastPathComponent().appendingPathComponent("checkpoint-\(UUID().uuidString).shidx")
        defer { try? FileManager.default.removeItem(at: url) }
        let frozen = snapshots.makeFrozenSnapshot(from: store, fsEventsUUID: nil)
        let changes = store.beginSaveChanges()
        let saved = try snapshots.write(frozen, to: url)
        let prepared = IndexStore(mappedBase: saved.base)
        XCTAssertEqual(store.activeNameSearch("find").results.count, 2)
        try Data([3, 4, 5]).write(to: item)
        XCTAssertTrue(store.apply(try XCTUnwrap(scanner.metadata(at: item.path))))
        try FileManager.default.removeItem(at: removed)
        XCTAssertTrue(store.remove(at: removed.path))
        let moved = root.appendingPathComponent("new")
        try FileManager.default.moveItem(at: directory, to: moved)
        XCTAssertTrue(store.apply(try XCTUnwrap(scanner.metadata(at: moved.path))))
        let old = moved.appendingPathComponent("find-me")
        let renamed = moved.appendingPathComponent("find-renamed")
        try FileManager.default.moveItem(at: old, to: renamed)
        XCTAssertTrue(store.apply(try XCTUnwrap(scanner.metadata(at: renamed.path))))
        try Data([7, 8]).write(to: removed)
        XCTAssertTrue(store.apply(try XCTUnwrap(scanner.metadata(at: removed.path))))
        store.setLastEventID(91)
        let fresh = IndexStore(rootPath: root.path, records: try scanner.scan(root: root.path).records)
        XCTAssertTrue(store.installSavedBase(prepared, changes: changes))
        XCTAssertEqual(store.lastEventID, 91)
        let query = store.activeNameSearch("find")
        XCTAssertFalse(query.scannedIndex)
        XCTAssertEqual(query.results, fresh.search("find"))
        XCTAssertEqual(store.totals, fresh.totals)
        XCTAssertEqual(Set(store.records.keys), Set(fresh.records.keys))
        XCTAssertEqual(try snapshots.store(from: snapshots.load(from: url)).recordCount, 4)
        let stale = store.beginSaveChanges()
        store.replaceAll(fresh.orderedRecords)
        XCTAssertFalse(store.installSavedBase(IndexStore(mappedBase: saved.base), changes: stale))
        XCTAssertEqual(store.search("find"), fresh.search("find"))
    }

    func testPreparedUpdatesRespectOverwritesMovesAndReplacedBase() throws {
        let root = try XCTUnwrap(temporaryDirectory)
        let files = (0..<48).map { root.appendingPathComponent("row-\($0)") }
        for path in files { try Data([1]).write(to: path) }
        let records = try scanner.scan(root: root.path).records
        let store = IndexStore(rootPath: root.path, records: records)
        let url = root.deletingLastPathComponent().appendingPathComponent("\(UUID()).shidx")
        defer { try? FileManager.default.removeItem(at: url) }
        try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: nil), to: url)
        let batch = try XCTUnwrap(store.prepareUpdates(records) { $0 })
        let old = try XCTUnwrap(store.record(at: files[0].path))
        try Data(repeating: 7, count: 9000).write(to: files[0])
        let latest = try XCTUnwrap(scanner.metadata(at: files[0].path))
        XCTAssertTrue(store.apply(latest, previous: batch))
        XCTAssertTrue(store.apply(old, previous: batch))
        XCTAssertEqual(store.record(at: old.path), old)
        XCTAssertTrue(store.apply(latest, previous: batch))
        let moved = root.appendingPathComponent("renamed")
        try FileManager.default.moveItem(at: files[1], to: moved)
        XCTAssertTrue(store.apply(try XCTUnwrap(scanner.metadata(at: moved.path)), previous: batch))
        try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: nil), to: url)
        XCTAssertTrue(store.apply(old, previous: batch))
        XCTAssertEqual(store.record(at: old.path), old)
        XCTAssertTrue(store.apply(latest, previous: batch))
        XCTAssertTrue(store.apply(try XCTUnwrap(scanner.metadata(at: root.path))))
        let fresh = IndexStore(rootPath: root.path, records: try scanner.scan(root: root.path).records)
        XCTAssertEqual(store.records, fresh.records)
        XCTAssertEqual(store.totals, fresh.totals)
    }

    func testSaveReplayPrefixKeepsConcurrentTailAndRejectsInvalidatedJournal() throws {
        let root = try XCTUnwrap(temporaryDirectory)
        let files = (0..<48).map { root.appendingPathComponent("item-\($0)") }
        for path in files { try Data([1]).write(to: path) }
        let store = IndexStore(rootPath: root.path, records: try scanner.scan(root: root.path).records)
        let url = root.deletingLastPathComponent().appendingPathComponent("\(UUID()).shidx")
        defer { try? FileManager.default.removeItem(at: url) }
        let saved = try snapshots.write(snapshots.makeFrozenSnapshot(from: store, fsEventsUUID: nil), to: url)
        let changes = store.beginSaveChanges()
        let prepared = IndexStore(mappedBase: saved.base)
        for file in files {
            try Data(repeating: 5, count: 80).write(to: file)
            XCTAssertTrue(store.apply(try XCTUnwrap(scanner.metadata(at: file.path))))
        }
        var replay = try XCTUnwrap(store.prepareSaveReplay(onto: prepared, changes: changes))
        let moved = root.appendingPathComponent("moved")
        try FileManager.default.moveItem(at: files[1], to: moved)
        XCTAssertTrue(store.apply(try XCTUnwrap(scanner.metadata(at: moved.path))))
        try FileManager.default.removeItem(at: files[2])
        XCTAssertTrue(store.remove(at: files[2].path))
        replay.run()
        XCTAssertEqual(replay.count, files.count)
        XCTAssertNotNil(prepared.record(at: files[2].path))
        try Data([3, 7]).write(to: files[0])
        XCTAssertTrue(store.apply(try XCTUnwrap(scanner.metadata(at: files[0].path))))
        XCTAssertTrue(store.apply(try XCTUnwrap(scanner.metadata(at: root.path))))
        store.setLastEventID(912)
        XCTAssertFalse(store.installSavedBase(IndexStore(mappedBase: saved.base), changes: changes, replayed: replay))
        XCTAssertTrue(store.installSavedBase(prepared, changes: changes, replayed: replay))
        XCTAssertEqual(store.lastEventID, 912)
        let fresh = IndexStore(rootPath: root.path, records: try scanner.scan(root: root.path).records)
        XCTAssertEqual(store.records, fresh.records)
        XCTAssertEqual(store.totals, fresh.totals)

        let stale = store.beginSaveChanges(limit: 32)
        let other = IndexStore(mappedBase: saved.base)
        for file in files.suffix(32) { XCTAssertTrue(store.remove(at: file.path)) }
        var invalid = try XCTUnwrap(store.prepareSaveReplay(onto: other, changes: stale))
        XCTAssertTrue(store.remove(at: files[3].path))
        invalid.run()
        XCTAssertFalse(store.installSavedBase(other, changes: stale, replayed: invalid))
        XCTAssertNil(store.record(at: files[3].path))
    }

    func testOverflowDuringSaveKeepsLiveStateAndNextCheckpoint() throws {
        let root = try XCTUnwrap(temporaryDirectory)
        let file = root.appendingPathComponent("match")
        try Data([1]).write(to: file)
        let record = try XCTUnwrap(scanner.metadata(at: file.path))
        let store = IndexStore(rootPath: root.path, records: try scanner.scan(root: root.path).records)
        let url = root.deletingLastPathComponent().appendingPathComponent("overflow-\(UUID().uuidString).shidx")
        defer { try? FileManager.default.removeItem(at: url) }
        let snapshot = try snapshots.write(snapshots.makeSnapshot(from: store, fsEventsUUID: nil), to: url)
        let changes = store.beginSaveChanges()
        for _ in 0..<8193 {
            XCTAssertTrue(store.remove(at: file.path))
            XCTAssertTrue(store.insert(record))
        }
        XCTAssertTrue(store.remove(at: file.path))
        XCTAssertFalse(store.installSavedBase(IndexStore(mappedBase: snapshot.base), changes: changes))
        XCTAssertNil(store.record(at: file.path))
        try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: nil), to: url)
        XCTAssertEqual(store.overlayRecordCount, 0)
        XCTAssertNil(try snapshots.store(from: snapshots.load(from: url)).record(at: file.path))
    }

    func testMappedBaseSupportsOverlayChangesAndCompaction() throws {
        let original = temporaryDirectory.appendingPathComponent("original.txt")
        try Data("one".utf8).write(to: original)
        let snapshotURL = temporaryDirectory.deletingLastPathComponent().appendingPathComponent("base-\(UUID().uuidString).shidx")
        defer { try? FileManager.default.removeItem(at: snapshotURL) }
        let initial = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records, lastEventID: 40)
        try snapshots.save(snapshots.makeSnapshot(from: initial, fsEventsUUID: "volume"), to: snapshotURL)

        let loaded = try snapshots.store(from: snapshots.load(from: snapshotURL))
        XCTAssertGreaterThan(loaded.mappedByteCount, 0)
        XCTAssertEqual(loaded.baseCount, 2)
        XCTAssertEqual(loaded.overlayRecordCount, 0)
        try Data("two-and-larger".utf8).write(to: original)
        XCTAssertTrue(loaded.apply(try XCTUnwrap(scanner.metadata(at: original.path))))
        let added = temporaryDirectory.appendingPathComponent("added.txt")
        try Data("added".utf8).write(to: added)
        XCTAssertTrue(loaded.insert(try XCTUnwrap(scanner.metadata(at: added.path))))
        XCTAssertEqual(loaded.overlayRecordCount, 1)
        XCTAssertEqual(loaded.totals(at: temporaryDirectory.path)?.logicalSize, 19)

        try snapshots.save(snapshots.makeSnapshot(from: loaded, fsEventsUUID: "volume"), to: snapshotURL)
        XCTAssertEqual(loaded.overlayRecordCount, 0)
        let compacted = try snapshots.store(from: snapshots.load(from: snapshotURL))
        XCTAssertEqual(compacted.recordCount, 3)
        XCTAssertEqual(compacted.records, loaded.records)
        XCTAssertEqual(compacted.totals, loaded.totals)
        XCTAssertEqual(compacted.overlayRecordCount, 0)
    }

    func testCompactionRemapsParentsAcrossDeletedWordAndAppendedRows() throws {
        let root = try XCTUnwrap(temporaryDirectory)
        let folder = root.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let child = folder.appendingPathComponent("child.txt")
        let files = (0..<129).map { root.appendingPathComponent("file-\($0)") }
        for file in files + [child] { try Data([42]).write(to: file) }

        // Root is row 0. Removing rows 63 through 127 also clears an entire
        // bitmap word before the directory and its child.
        let ordered = [root] + files + [folder, child]
        let records = try ordered.map { try XCTUnwrap(scanner.metadata(at: $0.path)) }
        let store = IndexStore(rootPath: root.path, records: records)
        let baseline = root.appendingPathComponent("base.shidx")
        try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: nil), to: baseline)
        for file in files[62..<127] { XCTAssertTrue(store.remove(at: file.path)) }

        let added = (0..<3).map { folder.appendingPathComponent("extra-\($0)") }
        for file in added {
            try Data([1, 2, 3]).write(to: file)
            XCTAssertTrue(store.insert(try XCTUnwrap(scanner.metadata(at: file.path))))
        }
        XCTAssertTrue(store.remove(at: added[0].path))
        XCTAssertTrue(store.remove(at: added[2].path))

        let url = root.appendingPathComponent("compacted.shidx")
        try writeBinary(snapshots.makeSnapshot(from: store, fsEventsUUID: nil), to: url)
        let restored = try snapshots.store(from: snapshots.load(from: url))
        XCTAssertEqual(restored.records, store.records)
        XCTAssertEqual(restored.totals, store.totals)
        XCTAssertEqual(restored.childPaths(at: folder.path), store.childPaths(at: folder.path))
        XCTAssertEqual(restored.baseCount, store.recordCount)
    }

    func testOverlayDirectoryMoveAndDeleteMatchFreshScan() throws {
        let directory = temporaryDirectory.appendingPathComponent("directory")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(repeating: 3, count: 128).write(to: directory.appendingPathComponent("file.bin"))
        let snapshotURL = temporaryDirectory.deletingLastPathComponent().appendingPathComponent("base-\(UUID().uuidString).shidx")
        defer { try? FileManager.default.removeItem(at: snapshotURL) }
        let initial = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        try snapshots.save(snapshots.makeSnapshot(from: initial, fsEventsUUID: nil), to: snapshotURL)
        let loaded = try snapshots.store(from: snapshots.load(from: snapshotURL))

        let file = directory.appendingPathComponent("file.bin")
        try Data(repeating: 4, count: 257).write(to: file)
        XCTAssertTrue(loaded.apply(try XCTUnwrap(scanner.metadata(at: file.path))))
        let moved = temporaryDirectory.appendingPathComponent("moved")
        try FileManager.default.moveItem(at: directory, to: moved)
        XCTAssertTrue(loaded.apply(try XCTUnwrap(scanner.metadata(at: moved.path))))
        let listed = try XCTUnwrap(loaded.directoryContents(at: moved.path).first)
        XCTAssertEqual(listed.id, moved.appendingPathComponent("file.bin").path)
        XCTAssertEqual(listed.metadata.logicalSize, 257)
        XCTAssertNil(listed.totals)
        try FileManager.default.removeItem(at: moved)
        loaded.remove(at: moved.path)
        let fresh = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        XCTAssertEqual(Set(loaded.records.keys), Set(fresh.records.keys))
        for record in fresh.records.values where record.kind != .directory {
            XCTAssertEqual(loaded.records[record.path], record)
        }
        XCTAssertEqual(loaded.totals, fresh.totals)
    }

    func testInPlaceDirectoryMoveSurvivesMappedRebase() throws {
        let directory = temporaryDirectory.appendingPathComponent("directory")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(repeating: 3, count: 128).write(to: directory.appendingPathComponent("file.bin"))
        let snapshotURL = temporaryDirectory.deletingLastPathComponent().appendingPathComponent("rebase-\(UUID().uuidString).shidx")
        defer { try? FileManager.default.removeItem(at: snapshotURL) }
        let initial = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        let result = try snapshots.write(snapshots.makeSnapshot(from: initial, fsEventsUUID: nil), to: snapshotURL)
        let loaded = try snapshots.store(from: snapshots.load(from: snapshotURL))
        XCTAssertTrue(loaded.activeNameSearch("file").scannedIndex)
        let changes = loaded.beginSaveChanges()
        let moved = temporaryDirectory.appendingPathComponent("moved")
        try FileManager.default.moveItem(at: directory, to: moved)

        XCTAssertTrue(loaded.apply(try XCTUnwrap(scanner.metadata(at: moved.path))))
        XCTAssertTrue(loaded.installSavedBase(IndexStore(mappedBase: result.base), changes: changes))
        let query = loaded.activeNameSearch("file")
        XCTAssertFalse(query.scannedIndex)
        XCTAssertEqual(query.results.map(\.id), [moved.appendingPathComponent("file.bin").path])

        let fresh = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        XCTAssertEqual(Set(loaded.records.keys), Set(fresh.records.keys))
        XCTAssertEqual(loaded.totals, fresh.totals)
        XCTAssertNotNil(loaded.record(at: moved.appendingPathComponent("file.bin").path))
    }

    func testCorruptAndTruncatedSnapshotsAreRejected() throws {
        try Data("payload".utf8).write(to: temporaryDirectory.appendingPathComponent("file.txt"))
        let snapshotURL = temporaryDirectory.deletingLastPathComponent().appendingPathComponent("base-\(UUID().uuidString).shidx")
        defer { try? FileManager.default.removeItem(at: snapshotURL) }
        let initial = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        try snapshots.save(snapshots.makeSnapshot(from: initial, fsEventsUUID: "volume"), to: snapshotURL)
        let valid = try Data(contentsOf: snapshotURL)

        let corruptURL = temporaryDirectory.deletingLastPathComponent().appendingPathComponent("corrupt-\(UUID().uuidString).shidx")
        defer { try? FileManager.default.removeItem(at: corruptURL) }
        try Data("broken".utf8).write(to: corruptURL)
        XCTAssertThrowsError(try snapshots.load(from: corruptURL))
        try valid.prefix(100).write(to: corruptURL)
        XCTAssertThrowsError(try snapshots.load(from: corruptURL))
        var flipped = valid
        flipped[flipped.count - 1] ^= 0xff
        try flipped.write(to: corruptURL)
        XCTAssertThrowsError(try snapshots.load(from: corruptURL))
    }

    func testReplacingSnapshotKeepsPreviousMappedSnapshotReadable() throws {
        let file = temporaryDirectory.appendingPathComponent("file.txt")
        try Data("before".utf8).write(to: file)
        let snapshotURL = temporaryDirectory.deletingLastPathComponent().appendingPathComponent("base-\(UUID().uuidString).shidx")
        defer { try? FileManager.default.removeItem(at: snapshotURL) }
        let initial = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        try snapshots.save(snapshots.makeSnapshot(from: initial, fsEventsUUID: nil), to: snapshotURL)
        let oldMapping = try snapshots.store(from: snapshots.load(from: snapshotURL))

        try Data("after-and-longer".utf8).write(to: file)
        let current = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        try snapshots.save(snapshots.makeSnapshot(from: current, fsEventsUUID: nil), to: snapshotURL)
        let newMapping = try snapshots.store(from: snapshots.load(from: snapshotURL))

        XCTAssertEqual(oldMapping.record(at: file.path)?.logicalSize, 6)
        XCTAssertEqual(newMapping.record(at: file.path)?.logicalSize, 16)
        XCTAssertEqual(oldMapping.search("file").count, 1)
        XCTAssertEqual(newMapping.search("file").count, 1)
    }

    func testLegacySnapshotRequiresRebuild() throws {
        let url = temporaryDirectory.appendingPathComponent("v5.shidx")
        var oldHeader = Data(repeating: 0, count: 128)
        oldHeader.replaceSubrange(..<8, with: "SHIDX001".utf8)
        oldHeader[8] = 5
        try oldHeader.write(to: url)
        XCTAssertThrowsError(try snapshots.load(from: url)) { error in
            guard case SnapshotError.unsupportedVersion(5) = error else {
                return XCTFail("Expected an unsupported snapshot version, got \(error)")
            }
        }
    }
}
