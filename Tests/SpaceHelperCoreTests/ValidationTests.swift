import CoreServices
import XCTest
@testable import SpaceHelperCore

final class ValidationTests: XCTestCase {
    private var temporaryDirectory: URL!
    private let scanner = DirectoryScanner()

    override func setUpWithError() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("space-helper-validation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
    }

    func testDirectoryMovePreservesWholeSubtreeAndTotals() throws {
        let oldDirectory = temporaryDirectory.appendingPathComponent("old")
        try FileManager.default.createDirectory(at: oldDirectory, withIntermediateDirectories: true)
        try Data(repeating: 4, count: 4096).write(to: oldDirectory.appendingPathComponent("file.bin"))
        let controller = IndexController(
            rootPath: temporaryDirectory.path,
            store: IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        )
        let newDirectory = temporaryDirectory.appendingPathComponent("new")
        try FileManager.default.moveItem(at: oldDirectory, to: newDirectory)
        let recordCount = controller.withStore { $0.recordCount }

        controller.process([
            FileSystemEvent(path: oldDirectory.path, flags: 0x800, eventID: 20),
            FileSystemEvent(path: newDirectory.path, flags: 0x800, eventID: 21),
        ])
        controller.withStore { store in
            XCTAssertNil(store.records[oldDirectory.path])
            XCTAssertNotNil(store.records[newDirectory.path])
            XCTAssertNotNil(store.records[newDirectory.appendingPathComponent("file.bin").path])
            XCTAssertEqual(store.totals[newDirectory.path]?.logicalSize, 4096)
            XCTAssertEqual(store.totals[temporaryDirectory.path]?.logicalSize, 4096)
            XCTAssertEqual(store.recordCount, recordCount)
        }
    }

    func testRenamedAndResizedFileBalancesBothParentsAndRoot() throws {
        let left = temporaryDirectory.appendingPathComponent("left")
        let right = temporaryDirectory.appendingPathComponent("right")
        for dir in [left, right] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        let original = left.appendingPathComponent("small")
        try Data(repeating: 2, count: 4096).write(to: original)
        let controller = IndexController(rootPath: temporaryDirectory.path,
            store: IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records))
        var previous = original
        for (index, destination) in [left.appendingPathComponent("larger"), right.appendingPathComponent("largest")].enumerated() {
            try FileManager.default.moveItem(at: previous, to: destination)
            try Data(repeating: 5, count: 65_536 * (index + 1)).write(to: destination)
            controller.process([FileSystemEvent(path: destination.path, flags: UInt32(kFSEventStreamEventFlagItemRenamed), eventID: UInt64(index + 1))])
            try assertFreshAndPersisted(controller)
            previous = destination
        }
    }

    func testPartialFileRenameBatchReconcilesUnreportedSiblingRemoval() throws {
        let old = temporaryDirectory.appendingPathComponent("old")
        let new = temporaryDirectory.appendingPathComponent("new")
        let sibling = temporaryDirectory.appendingPathComponent("unreported")
        try Data([1]).write(to: old)
        try Data([2, 3]).write(to: sibling)
        let controller = IndexController(rootPath: temporaryDirectory.path,
            store: IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records))

        try FileManager.default.moveItem(at: old, to: new)
        try FileManager.default.removeItem(at: sibling)
        let flags = UInt32(kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemIsFile)
        controller.process([FileSystemEvent(path: old.path, flags: flags, eventID: 41),
                            FileSystemEvent(path: new.path, flags: flags, eventID: 42)])
        try assertFreshAndPersisted(controller)
        XCTAssertEqual(controller.withStore { $0.lastEventID }, 42)
    }

    func testSameDirectoryPathWithNewIdentityReplacesNestedChildren() throws {
        let subtree = temporaryDirectory.appendingPathComponent("target")
        let nested = subtree.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data([1]).write(to: nested.appendingPathComponent("old"))
        let controller = IndexController(rootPath: temporaryDirectory.path,
            store: IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records))
        let moved = temporaryDirectory.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try FileManager.default.moveItem(at: subtree, to: moved)
        defer { try? FileManager.default.removeItem(at: moved) }
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data(repeating: 4, count: 65536).write(to: nested.appendingPathComponent("new"))
        controller.process([FileSystemEvent(path: subtree.path, flags: UInt32(kFSEventStreamEventFlagItemRenamed), eventID: 9)])
        try assertFreshAndPersisted(controller)
    }

    private func assertFreshAndPersisted(_ controller: IndexController, file: StaticString = #filePath, line: UInt = #line) throws {
        let fresh = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        let url = temporaryDirectory.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".shidx")
        defer { try? FileManager.default.removeItem(at: url) }
        try controller.saveSnapshot(to: url)
        let snapshots = SnapshotStore()
        let restored = try snapshots.store(from: snapshots.load(from: url))
        for store in [controller.withStore { $0 }, restored] {
            XCTAssertEqual(Set(store.records.keys), Set(fresh.records.keys), file: file, line: line)
            XCTAssertEqual(store.totals, fresh.totals, file: file, line: line)
        }
    }

    func testSubtreeInstallComparesSiblingsAcrossMovesAndTypeReplacements() throws {
        let root = temporaryDirectory!
        let scope = root.appendingPathComponent("scope")
        let untouched = root.appendingPathComponent("outside")
        let nested = scope.appendingPathComponent("removed/deep")
        let parent = scope.appendingPathComponent("kept")
        for dir in [nested, parent, untouched] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let moved = scope.appendingPathComponent("move.dat")
        let replaced = scope.appendingPathComponent("change")
        for file in [moved, replaced, nested.appendingPathComponent("old.dat"), untouched.appendingPathComponent("outside.dat")] {
            try Data([1]).write(to: file)
        }
        let store = IndexStore(rootPath: root.path, records: try scanner.scan(root: root.path).records)
        let controller = IndexController(rootPath: root.path, store: store)
        _ = store.activeNameSearch(".dat")
        try FileManager.default.removeItem(at: scope.appendingPathComponent("removed"))
        try Data([3]).write(to: scope.appendingPathComponent("removed"))
        try FileManager.default.moveItem(at: moved, to: parent.appendingPathComponent("moved.dat"))
        try FileManager.default.removeItem(at: replaced)
        try FileManager.default.createDirectory(at: replaced, withIntermediateDirectories: false)
        try Data([5, 6]).write(to: replaced.appendingPathComponent("new.dat"))

        let replacement = IndexStore(rootPath: scope.path, records: try scanner.scan(root: scope.path).records)
        XCTAssertTrue(store.reconcileSubtree(from: replacement, at: scope.path))
        let revision = store.revision
        XCTAssertTrue(store.reconcileSubtree(from: replacement, at: scope.path))
        XCTAssertEqual(store.revision, revision)
        XCTAssertEqual(store.activeNameSearch(".dat").results, store.search(".dat", limit: 100))
        try assertFreshAndPersisted(controller)
    }

    func testPreparedSubtreeIncludesConcurrentChangesAcrossSnapshotRemap() throws {
        let root = temporaryDirectory!
        let scope = root.appendingPathComponent("scope")
        let branch = scope.appendingPathComponent("renamed")
        try FileManager.default.createDirectory(at: branch, withIntermediateDirectories: true)
        let file = branch.appendingPathComponent("file.dat")
        try Data([1]).write(to: file)
        let stable = scope.appendingPathComponent("stable.dat")
        try Data([2]).write(to: stable)
        let store = IndexStore(rootPath: root.path, records: try scanner.scan(root: root.path).records)
        let (baseline, concurrent) = store.beginSubtreeComparison()
        let differences = baseline.beginSaveChanges()

        let moved = scope.appendingPathComponent("moved")
        try FileManager.default.moveItem(at: branch, to: moved)
        try Data([3, 4, 5]).write(to: stable)
        let replacement = IndexStore(rootPath: scope.path, records: try scanner.scan(root: scope.path).records)
        XCTAssertTrue(baseline.reconcileSubtree(from: replacement, at: scope.path))

        // Only the live copy sees these changes while the comparison is in flight.
        let ghost = scope.appendingPathComponent("ghost")
        XCTAssertTrue(store.move(from: branch.path, to: ghost.path, metadata: try XCTUnwrap(store.record(at: branch.path))))
        XCTAssertTrue(store.remove(at: stable.path))
        let outside = root.appendingPathComponent("outside.dat")
        try Data([6]).write(to: outside)
        XCTAssertTrue(store.apply(try XCTUnwrap(scanner.metadata(at: outside.path))))
        _ = store.activeNameSearch(".dat")
        let saved = root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: saved) }
        let snapshots = SnapshotStore()
        try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: nil), to: saved)

        XCTAssertTrue(store.installComparedSubtrees(from: replacement, at: [scope.path], differences: differences, concurrent: concurrent))
        XCTAssertNil(store.record(at: ghost.path))
        XCTAssertEqual(store.activeNameSearch(".dat").results, store.search(".dat", limit: 100))
        try assertFreshAndPersisted(IndexController(rootPath: root.path, store: store))
    }

    func testPreparedSubtreeFallsBackAfterJournalOverflow() throws {
        let folder = temporaryDirectory!
        let file = folder.appendingPathComponent("stable")
        try Data([1]).write(to: file)
        let store = IndexStore(rootPath: folder.path, records: try scanner.scan(root: folder.path).records)
        let (baseline, concurrent) = store.beginSubtreeComparison()
        let differences = baseline.beginSaveChanges()
        let record = try XCTUnwrap(store.record(at: file.path))
        let transient = folder.appendingPathComponent("transient").path
        let extra = record.replacing(path: transient, name: "transient")
        for _ in 0..<8_193 {
            XCTAssertTrue(store.insert(extra))
            XCTAssertTrue(store.remove(at: transient))
        }
        XCTAssertTrue(store.remove(at: file.path))
        let replacement = IndexStore(rootPath: folder.path, records: try scanner.scan(root: folder.path).records)
        XCTAssertTrue(baseline.reconcileSubtree(from: replacement, at: folder.path))
        var fallback: IndexStore.SubtreeInstallFallback?
        XCTAssertTrue(store.installComparedSubtrees(from: replacement, at: [folder.path], differences: differences, concurrent: concurrent) {
            fallback = $0
        })
        XCTAssertEqual(fallback, .concurrentOverflow)
        XCTAssertEqual(store.record(at: file.path), record)
        try assertFreshAndPersisted(IndexController(rootPath: folder.path, store: store))
    }

    func testOverflowingSubtreeComparisonStopsBeforeFinishingAndLiveInstallReconciles() throws {
        let root = temporaryDirectory!
        let scope = root.appendingPathComponent("scope")
        let nested = scope.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let original = scope.appendingPathComponent("original")
        let moved = nested.appendingPathComponent("moved")
        try Data(repeating: 1, count: 4096).write(to: original)
        let store = IndexStore(rootPath: root.path, records: try scanner.scan(root: root.path).records, lastEventID: 80)
        let (baseline, concurrent) = store.beginSubtreeComparison()
        let differences = baseline.beginSaveChanges(limit: 2)

        try FileManager.default.moveItem(at: original, to: moved)
        for index in 0..<8 {
            let parent = index.isMultiple(of: 2) ? scope : nested
            try Data(repeating: 2, count: 4096 * (index + 1)).write(to: parent.appendingPathComponent("new-\(index)"))
        }
        try FileManager.default.linkItem(at: moved, to: scope.appendingPathComponent("linked"))
        let replacement = IndexStore(rootPath: scope.path, records: try scanner.scan(root: scope.path).records)

        XCTAssertFalse(baseline.reconcileSubtree(from: replacement, at: scope.path, whileRecording: differences))
        XCTAssertFalse(differences.isValid)
        XCTAssertLessThan(baseline.recordCount, replacement.recordCount)
        var fallback: IndexStore.SubtreeInstallFallback?
        XCTAssertTrue(store.installComparedSubtrees(from: replacement, at: [scope.path], differences: differences, concurrent: concurrent) {
            fallback = $0
        })
        XCTAssertEqual(fallback, .differencesOverflow)
        XCTAssertEqual(store.lastEventID, 80)
        try assertFreshAndPersisted(IndexController(rootPath: root.path, store: store))
    }

    func testPreparedSubtreeCannotAttachBelowMovedAncestor() throws {
        let root = temporaryDirectory!
        let parent = root.appendingPathComponent("parent")
        let scope = parent.appendingPathComponent("child")
        try FileManager.default.createDirectory(at: scope, withIntermediateDirectories: true)
        let store = IndexStore(rootPath: root.path, records: try scanner.scan(root: root.path).records)
        let (baseline, concurrent) = store.beginSubtreeComparison()
        let differences = baseline.beginSaveChanges()
        let replacement = IndexStore(rootPath: scope.path, records: try scanner.scan(root: scope.path).records)
        XCTAssertTrue(baseline.reconcileSubtree(from: replacement, at: scope.path))
        let moved = root.appendingPathComponent("moved")
        try FileManager.default.moveItem(at: parent, to: moved)
        XCTAssertTrue(store.move(from: parent.path, to: moved.path, metadata: try XCTUnwrap(scanner.metadata(at: moved.path))))
        XCTAssertFalse(store.installComparedSubtrees(from: replacement, at: [scope.path], differences: differences, concurrent: concurrent))
        try assertFreshAndPersisted(IndexController(rootPath: root.path, store: store))
    }

    func testInPlaceDirectoryMoveAdvancesRevisionOnce() throws {
        let oldDirectory = temporaryDirectory.appendingPathComponent("old")
        try FileManager.default.createDirectory(at: oldDirectory, withIntermediateDirectories: true)
        try Data(repeating: 4, count: 4096).write(to: oldDirectory.appendingPathComponent("file.bin"))
        let store = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        let newDirectory = temporaryDirectory.appendingPathComponent("new")
        try FileManager.default.moveItem(at: oldDirectory, to: newDirectory)
        let revision = store.revision
        let recordCount = store.recordCount
        let metadata = try XCTUnwrap(scanner.metadata(at: newDirectory.path))

        XCTAssertTrue(store.move(from: oldDirectory.path, to: newDirectory.path, metadata: metadata))
        XCTAssertEqual(store.revision, revision + 1)
        XCTAssertEqual(store.recordCount, recordCount)
        XCTAssertNotNil(store.record(at: newDirectory.appendingPathComponent("file.bin").path))
    }

    func testParentHintCleansOnlyRemovedCoverageAndKeepsMovedIdentities() throws {
        let files = FileManager.default
        let folder = temporaryDirectory.appendingPathComponent("工作区")
        let outside = temporaryDirectory.appendingPathComponent("source")
        let gone = folder.appendingPathComponent("gone")
        let other = folder.appendingPathComponent("gone-too")
        for dir in [gone, other] { try files.createDirectory(at: dir, withIntermediateDirectories: true) }
        try Data(repeating: 1, count: 4096).write(to: outside)
        let store = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        let original = try XCTUnwrap(store.identity(atPath: outside.path))
        let retained = other.path + "/restricted"
        store.recordScanCoverage(excludedPaths: [], issues: [
            ScanIssue(path: gone.path + "/restricted", code: EPERM),
            ScanIssue(path: retained, code: EACCES)
        ], since: 1)
        let controller = IndexController(rootPath: temporaryDirectory.path, store: store)
        try files.removeItem(at: gone)
        let target = folder.appendingPathComponent("moved")
        try files.moveItem(at: outside, to: target)
        for i in 0..<32 {
            try Data([UInt8(i)]).write(to: folder.appendingPathComponent("条目-\(i)"))
        }
        controller.process([FileSystemEvent(path: folder.path + "/./", flags: 0, eventID: 91)])
        XCTAssertEqual(controller.coverageIssues().map(\.path), [retained])
        controller.withStore {
            XCTAssertNil($0.identity(atPath: outside.path))
            XCTAssertEqual($0.identity(atPath: target.path), original)
            XCTAssertEqual($0.lastEventID, 91)
        }
        try assertFreshAndPersisted(controller)
    }

    func testRepeatedSiblingEventsResolveCurrentParentsAfterReplacement() throws {
        let files = FileManager.default
        let parent = temporaryDirectory.appendingPathComponent("深/一/二")
        try files.createDirectory(at: parent, withIntermediateDirectories: true)
        let rows = (0..<48).map { parent.appendingPathComponent("entry-\($0)") }
        for url in rows { try Data([0]).write(to: url) }
        let store = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        let controller = IndexController(rootPath: temporaryDirectory.path, store: store)
        let moved = temporaryDirectory.appendingPathComponent("relocated")
        try files.moveItem(at: parent, to: moved)
        try files.createDirectory(at: parent, withIntermediateDirectories: true)
        for url in rows { try Data([1, 2]).write(to: url) }
        let flags = UInt32(kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemIsDir)
        controller.process([FileSystemEvent(path: moved.path, flags: flags, eventID: 2),
                            FileSystemEvent(path: parent.path, flags: flags, eventID: 3)])
        controller.process(rows.enumerated().map {
            FileSystemEvent(path: $0.element.path, flags: UInt32(kFSEventStreamEventFlagItemModified), eventID: UInt64(4 + $0.offset))
        })
        XCTAssertEqual(controller.withStore { $0.lastEventID }, 51)
        try assertFreshAndPersisted(controller)
    }

    func testChildLookupCacheTracksInsertDeleteAndMove() throws {
        let first = temporaryDirectory.appendingPathComponent("first.txt")
        try Data("first".utf8).write(to: first)
        let store = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        XCTAssertNotNil(store.record(at: first.path))
        let second = temporaryDirectory.appendingPathComponent("second.txt")
        try Data("second".utf8).write(to: second)
        XCTAssertTrue(store.apply(try XCTUnwrap(scanner.metadata(at: second.path))))
        XCTAssertNotNil(store.record(at: second.path))
        store.remove(at: first.path)
        XCTAssertNil(store.record(at: first.path))
        let moved = temporaryDirectory.appendingPathComponent("moved.txt")
        try FileManager.default.moveItem(at: second, to: moved)
        XCTAssertTrue(store.move(from: second.path, to: moved.path, metadata: try XCTUnwrap(scanner.metadata(at: moved.path))))
        XCTAssertNil(store.record(at: second.path))
        XCTAssertNotNil(store.record(at: moved.path))
        XCTAssertEqual(store.recordCount, 2)
    }

    func testWarmChildLookupDiffCountsAdditionsRemovalsAndReplacements() throws {
        let first = temporaryDirectory.appendingPathComponent("first")
        let second = temporaryDirectory.appendingPathComponent("second")
        try Data().write(to: first)
        try Data().write(to: second)
        let path = temporaryDirectory.path
        let records = try scanner.scan(root: path).records
        let store = IndexStore(rootPath: path, records: records)
        let inode = try XCTUnwrap(store.record(at: first.path)).identity.fileID
        let listing: [String: UInt64] = ["first": inode + 1, "new": inode]
        XCTAssertNil(store.changedChildNames(at: path, listing: listing, limit: 2))
        let changes = try XCTUnwrap(store.changedChildNames(at: path, listing: listing, limit: 3))
        XCTAssertEqual(Set(changes), ["first", "second", "new"])
        XCTAssertEqual(changes.count, 3)
        var additions = ["first": inode, "second": try XCTUnwrap(store.record(at: second.path)).identity.fileID]
        for i in 0..<128 { additions["new-\(i)"] = inode }
        let cold = IndexStore(rootPath: path, records: records)
        for index in [store, cold] {
            let bounded = try XCTUnwrap(index.changedChildNames(at: path, listing: additions, limit: 128))
            XCTAssertEqual(Set(bounded), Set((0..<128).map { "new-\($0)" }))
        }
        additions["one-more"] = inode
        XCTAssertNil(store.changedChildNames(at: path, listing: additions, limit: 128))
        XCTAssertNil(cold.changedChildNames(at: path, listing: additions, limit: 128))
    }

    func testRemovingShadowingNameFromWarmLookupRevealsOlderRow() throws {
        let first = temporaryDirectory.appendingPathComponent("first")
        let second = temporaryDirectory.appendingPathComponent("second")
        try Data().write(to: first)
        try Data().write(to: second)
        let path = temporaryDirectory.path
        let store = IndexStore(rootPath: path, records: try scanner.scan(root: path).records)
        let original = try XCTUnwrap(store.record(at: first.path))
        let other = try XCTUnwrap(store.record(at: second.path))
        let shadow = other.replacing(path: first.path, name: "first")
        XCTAssertTrue(store.move(from: second.path, to: first.path, metadata: shadow))
        XCTAssertEqual(store.record(at: first.path)?.identity, other.identity)
        let listing = ["first": other.identity.fileID]
        XCTAssertEqual(store.changedChildNames(at: path, listing: listing, limit: 1), ["first"])
        XCTAssertTrue(store.remove(at: first.path))
        XCTAssertEqual(store.record(at: first.path)?.identity, original.identity)
        XCTAssertEqual(store.changedChildNames(at: path, listing: ["first": original.identity.fileID], limit: 0), [])
    }

    func testApplyingUnchangedRecordDoesNotAdvanceRevision() throws {
        let file = temporaryDirectory.appendingPathComponent("unchanged.txt")
        try Data("same".utf8).write(to: file)
        let store = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        let metadata = try XCTUnwrap(store.record(at: file.path))
        let revision = store.revision
        let totals = store.totals

        XCTAssertTrue(store.apply(metadata))
        XCTAssertEqual(store.revision, revision)
        XCTAssertEqual(store.totals, totals)
    }

    func testRepeatedDeepReconciliationWithoutChangesDoesNotAdvanceRevision() throws {
        for index in 0..<200 {
            try Data("same".utf8).write(to: temporaryDirectory.appendingPathComponent("file-\(index).txt"))
        }
        let store = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        let controller = IndexController(rootPath: temporaryDirectory.path, store: store)
        let revision = store.revision
        let totals = store.totals
        let event = FileSystemEvent(
            path: temporaryDirectory.path,
            flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs),
            eventID: 1
        )

        controller.process([event, event])
        controller.process([event])
        XCTAssertEqual(store.revision, revision)
        XCTAssertEqual(store.totals, totals)
    }

    func testSamePathReplacementClearsPreviousIdentityMapping() throws {
        let file = temporaryDirectory.appendingPathComponent("replacement.txt")
        try Data("old".utf8).write(to: file)
        let old = try XCTUnwrap(scanner.metadata(at: file.path))
        let store = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        try FileManager.default.removeItem(at: file)
        try Data("new".utf8).write(to: file)
        let replacement = try XCTUnwrap(scanner.metadata(at: file.path))

        XCTAssertNotEqual(old.identity, replacement.identity)
        XCTAssertTrue(store.apply(replacement))
        XCTAssertNil(store.identityToPath[old.identity])
        XCTAssertEqual(store.identityToPath[replacement.identity], file.path)
    }

    func testBatchCreateModifyRenameAndDeleteConvergesToFreshScan() throws {
        let controller = IndexController(rootPath: temporaryDirectory.path)
        var events: [FileSystemEvent] = []
        for index in 0..<120 {
            let file = temporaryDirectory.appendingPathComponent("file-\(index).txt")
            try Data("initial-\(index)".utf8).write(to: file)
            events.append(FileSystemEvent(path: file.path, flags: 0x100, eventID: UInt64(index + 1)))
        }
        controller.process(events.reversed())

        var finalEvents: [FileSystemEvent] = []
        for index in 0..<120 {
            let original = temporaryDirectory.appendingPathComponent("file-\(index).txt")
            if index.isMultiple(of: 12) {
                try FileManager.default.removeItem(at: original)
                finalEvents.append(FileSystemEvent(path: original.path, flags: 0x200, eventID: UInt64(100 + index)))
            } else if index.isMultiple(of: 8) {
                let moved = temporaryDirectory.appendingPathComponent("renamed-\(index).txt")
                try FileManager.default.moveItem(at: original, to: moved)
                finalEvents.append(FileSystemEvent(path: original.path, flags: 0x800, eventID: UInt64(200 + index)))
                finalEvents.append(FileSystemEvent(path: moved.path, flags: 0x800, eventID: UInt64(300 + index)))
            } else {
                try Data(repeating: UInt8(index % 251), count: index * 16).write(to: original)
                finalEvents.append(FileSystemEvent(path: original.path, flags: 0x1000, eventID: UInt64(400 + index)))
            }
        }
        controller.process(finalEvents.reversed())
        let fresh = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        controller.withStore { store in
            XCTAssertEqual(store.records, fresh.records)
            XCTAssertEqual(store.totals, fresh.totals)
        }
    }

    func testMappedFileBurstInSiblingDirectoriesMatchesFreshScan() throws {
        let root = temporaryDirectory.appendingPathComponent("tree")
        let first = root.appendingPathComponent("one")
        let other = root.appendingPathComponent("two")
        for directory in [first, other] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for i in 0..<64 { try Data([1]).write(to: directory.appendingPathComponent("row-\(i)")) }
        }
        let store = IndexStore(rootPath: root.path, records: try scanner.scan(root: root.path).records)
        let snapshots = SnapshotStore()
        let url = temporaryDirectory.appendingPathComponent("initial.shidx")
        try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: nil), to: url)
        let controller = IndexController(rootPath: root.path, store: store)
        var events: [FileSystemEvent] = []
        for i in 0..<64 {
            let source = first.appendingPathComponent("row-\(i)")
            let destination = other.appendingPathComponent("new-\(i)")
            let replaced = other.appendingPathComponent("row-\(i)")
            try FileManager.default.moveItem(at: source, to: destination)
            try Data(repeating: 2, count: 100 + i).write(to: replaced, options: .atomic)
            try Data(repeating: 3, count: 200 + i).write(to: source)
            for file in [destination, replaced, source] {
                events.append(FileSystemEvent(path: file.path, flags: UInt32(kFSEventStreamEventFlagItemModified),
                                              eventID: UInt64(events.count + 1)))
            }
        }
        controller.process(events)
        let fresh = IndexStore(rootPath: root.path, records: try scanner.scan(root: root.path).records)
        // Directory enumeration and a single-path stat can return different
        // directory link counts. Files must still match in every field.
        XCTAssertEqual(store.recordCount, fresh.recordCount)
        for (path, expected) in fresh.records {
            XCTAssertTrue(try XCTUnwrap(store.record(at: path)).isSemanticallyEqual(to: expected), path)
        }
        XCTAssertEqual(store.totals, fresh.totals)
        XCTAssertEqual(store.lastEventID, UInt64(events.count))
        XCTAssertTrue(controller.currentStatus().eventQueueCaughtUp)
    }

    func testRepeatedWritesUseLatestOnDiskState() throws {
        let file = temporaryDirectory.appendingPathComponent("log.txt")
        let controller = IndexController(rootPath: temporaryDirectory.path)
        for index in 1...100 {
            try Data(repeating: UInt8(index % 251), count: index * 32).write(to: file)
        }
        controller.process([FileSystemEvent(path: file.path, flags: 0x1000, eventID: 1)])
        XCTAssertEqual(controller.withStore { $0.records[file.path]?.logicalSize }, 3200)
        XCTAssertEqual(controller.withStore { $0.totals[temporaryDirectory.path]?.logicalSize }, 3200)
    }

    func testMismatchedFSEventsUUIDForcesRecoveryScan() throws {
        try Data("current".utf8).write(to: temporaryDirectory.appendingPathComponent("current.txt"))
        let stale = IndexStore(rootPath: temporaryDirectory.path)
        let controller = IndexController(
            rootPath: temporaryDirectory.path,
            store: stale,
            savedFSEventsUUID: "different-volume-history"
        )
        try controller.start()
        XCTAssertEqual(controller.currentStatus().recoveryCount, 1)
        XCTAssertNotNil(controller.withStore { $0.records[temporaryDirectory.appendingPathComponent("current.txt").path] })
        controller.stop()
    }

    func testSearchSupportsNameKindSizeAndDeterministicLimit() throws {
        try Data(repeating: 1, count: 1024).write(to: temporaryDirectory.appendingPathComponent("small.txt"))
        try Data(repeating: 1, count: 1024 * 1024).write(to: temporaryDirectory.appendingPathComponent("large.bin"))
        let folder = temporaryDirectory.appendingPathComponent("large-folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)

        XCTAssertEqual(store.search("large").map(\.metadata.name), ["large-folder", "large.bin"])
        XCTAssertEqual(store.search("", kind: .directory).map(\.metadata.name), [temporaryDirectory.lastPathComponent, "large-folder"])
        XCTAssertEqual(store.search("", minimumAllocatedSize: 1024 * 1024).map(\.metadata.name), ["large.bin"])
        XCTAssertEqual(store.search("", limit: 2).count, 2)
    }

    func testDirectoryContentsOnlyReturnsDirectChildrenWithAggregateTotals() throws {
        let folder = temporaryDirectory.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 2048).write(to: folder.appendingPathComponent("nested.bin"))
        try Data("root".utf8).write(to: temporaryDirectory.appendingPathComponent("root.txt"))
        let store = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)

        let rootContents = store.directoryContents(at: temporaryDirectory.path)
        XCTAssertEqual(Set(rootContents.map(\.metadata.name)), ["folder", "root.txt"])
        XCTAssertEqual(rootContents.first { $0.metadata.name == "folder" }?.totals?.logicalSize, 2048)
        XCTAssertNil(rootContents.first { $0.metadata.name == "root.txt" }?.totals)
        XCTAssertEqual(store.directoryContents(at: folder.path).map(\.metadata.name), ["nested.bin"])
        XCTAssertTrue(store.directoryContents(at: temporaryDirectory.appendingPathComponent("root.txt").path).isEmpty)

        store.remove(at: folder.appendingPathComponent("nested.bin").path)
        XCTAssertTrue(store.directoryContents(at: folder.path).isEmpty)
    }

    func testRootChangedEventRebuildsFromCurrentFilesystem() throws {
        let controller = IndexController(
            rootPath: temporaryDirectory.path,
            store: IndexStore(rootPath: temporaryDirectory.path)
        )
        try Data("root-change".utf8).write(to: temporaryDirectory.appendingPathComponent("root-change.txt"))
        controller.process([FileSystemEvent(path: temporaryDirectory.path, flags: 0x20, eventID: 50)])
        XCTAssertEqual(controller.currentStatus().recoveryCount, 1)
        XCTAssertNotNil(controller.withStore { $0.records[temporaryDirectory.appendingPathComponent("root-change.txt").path] })
    }

    func testPartialRebuildUpdatesOnlyTargetSubtreeAndParentTotals() throws {
        let target = temporaryDirectory.appendingPathComponent("target")
        let other = temporaryDirectory.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let targetFile = target.appendingPathComponent("target.txt")
        let otherFile = other.appendingPathComponent("other.txt")
        try Data("a".utf8).write(to: targetFile)
        try Data("b".utf8).write(to: otherFile)
        let controller = IndexController(
            rootPath: temporaryDirectory.path,
            store: IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        )
        try Data("target-change".utf8).write(to: targetFile)
        try Data("other-change".utf8).write(to: otherFile)

        XCTAssertTrue(controller.calibrateFully(at: target.path))
        XCTAssertEqual(controller.withStore { $0.record(at: targetFile.path)?.logicalSize }, 13)
        XCTAssertEqual(controller.withStore { $0.record(at: otherFile.path)?.logicalSize }, 1)
        XCTAssertEqual(controller.withStore { $0.totals(at: target.path)?.logicalSize }, 13)
        XCTAssertEqual(controller.withStore { $0.totals(at: temporaryDirectory.path)?.logicalSize }, 14)

        XCTAssertTrue(controller.calibrateFully())
        let fresh = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        controller.withStore { store in
            XCTAssertEqual(store.records, fresh.records)
            XCTAssertEqual(store.totals, fresh.totals)
        }
    }

    func testCanonicalEventPathMapsDataVolumeToVisibleRoot() {
        XCTAssertEqual(PathRules.canonicalEventPath("/System/Volumes/Data/Users/example/file", under: "/"), "/Users/example/file")
        XCTAssertEqual(PathRules.canonicalEventPath("/System/Volumes/Data", under: "/"), StartupLayout.data)
        XCTAssertEqual(PathRules.canonicalEventPath("/System/Volumes/Data/file", under: "/tmp/root"), "/System/Volumes/Data/file")
    }

    func testPrivatePathsKeepTheirScanKeysAcrossAliasesAndDeletion() throws {
        let scanner = DirectoryScanner()
        let paths = ["/", "/private", "/private/var", "/private/var/folders", "/var"]
        let store = IndexStore(rootPath: "/", records: try paths.map { try XCTUnwrap(scanner.metadata(at: $0)) })
        XCTAssertEqual(store.record(at: "/private/var/folders")?.path, "/private/var/folders")
        XCTAssertEqual(store.record(at: "/var")?.kind, .symlink)
        XCTAssertNotNil(store.totals(at: "/private/var"))
        for name in ["/var/folders/file", "/private/var/folders/file", "/System/Volumes/Data/private/var/folders/file"] {
            XCTAssertEqual(PathRules.canonicalEventPath(name, under: "/"), "/private/var/folders/file")
            XCTAssertEqual(PathRules.canonicalEventPath(name, under: "/var/folders"), "/var/folders/file")
        }
        XCTAssertEqual(PathRules.canonicalEventPath("/tmp", under: "/"), "/tmp")
        let file = "/private/tmp/space-helper-path-\(UUID().uuidString)"
        try Data().write(to: URL(fileURLWithPath: file))
        XCTAssertEqual(PathRules.normalize(file), file)
        try FileManager.default.removeItem(atPath: file)
        XCTAssertEqual(PathRules.normalize(file), file)
    }

    func testEventJournalCoalescesSamePathOnArrival() {
        var journal = EventJournal(rootPath: "/")
        for eventID in 1...5_000 {
            XCTAssertFalse(journal.append(contentsOf: [
                FileSystemEvent(path: "/Users/log.txt", flags: 0x1000, eventID: UInt64(eventID))
            ]))
        }
        XCTAssertEqual(journal.count, 1)
        XCTAssertFalse(journal.didPrune)
        XCTAssertEqual(journal.events[0].eventID, 5_000)
    }

    func testStartupBurstKeepsPathsHistoryAndFilteredCursorUntilDrain() throws {
        var journal = EventJournal(rootPath: "/", pathsAreScoped: true)
        let flags = UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemModified)
        let events = (1...4_110).map { FileSystemEvent(path: "/d/f\($0)", flags: flags, eventID: UInt64($0)) }
        let done = FileSystemEvent(path: "/", flags: UInt32(kFSEventStreamEventFlagHistoryDone), eventID: 4_111)
        XCTAssertFalse(journal.appendDuringStartup(.init(events: events)))
        XCTAssertFalse(journal.appendDuringStartup(.init(events: [done, events[0]], filteredThrough: 4_112)))
        XCTAssertFalse(journal.didPrune)
        XCTAssertEqual(journal.receivedThrough, 4_112)
        let batch = journal.drainLive()
        XCTAssertEqual(batch.filteredThrough, 4_112)
        XCTAssertEqual(batch.events.count, events.count + 1)
        XCTAssertEqual(Set(batch.events.map(\.path)), Set((events + [done]).map(\.path)))
        XCTAssertTrue(journal.isEmpty)
        XCTAssertNotNil(journal.appendLive(contentsOf: events, filteredThrough: 0))
    }

    func testStartupPressureKeepsCoveringScanAndEarliestAndLatestEvents() throws {
        var journal = EventJournal(rootPath: "/", pathsAreScoped: true)
        let flags = UInt32(kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemIsFile)
        let events = (1...EventJournal.deepReplayLimit + 1).map {
            FileSystemEvent(path: "/dir/f\($0)", flags: flags, eventID: UInt64($0))
        }
        XCTAssertTrue(journal.appendDuringStartup(.init(events: events)))
        XCTAssertTrue(journal.didPrune)
        XCTAssertLessThanOrEqual(journal.count, EventJournal.defaultLimit)
        let scope = try XCTUnwrap(journal.drainLive().events.first)
        XCTAssertEqual(scope.path, "/dir")
        XCTAssertEqual(scope.firstEventID, 1)
        XCTAssertEqual(scope.eventID, UInt64(events.count))
    }

    func testEventJournalTracksAndResetsOldestEventAge() {
        var journal = EventJournal(rootPath: "/")
        XCTAssertEqual(journal.oldestEventAgeMilliseconds, 0)
        journal.append(contentsOf: [FileSystemEvent(path: "/Users/log.txt", flags: 0, eventID: 1)])
        Thread.sleep(forTimeInterval: 0.02)
        XCTAssertGreaterThanOrEqual(journal.oldestEventAgeMilliseconds, 15)
        _ = journal.drain()
        XCTAssertEqual(journal.oldestEventAgeMilliseconds, 0)
        XCTAssertTrue(journal.isEmpty)
    }

    func testSlicedRemovalsKeepFailureAndFilteredFenceUntilLastDrain() throws {
        var journal = EventJournal(rootPath: "/")
        let flags = UInt32(kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemIsDir)
        let events = (1...5000).map { FileSystemEvent(path: "/gone-\($0)", flags: flags, eventID: UInt64($0)) }
        let first = try XCTUnwrap(journal.appendLive(contentsOf: events, filteredThrough: 6010, liveAfter: 0))
        XCTAssertEqual(first.filteredThrough, 0)
        XCTAssertEqual(first.events.count, 512)
        journal.earlierSliceFailed = true
        var paths = Set(first.events.map(\.path))
        while !journal.isEmpty {
            let next = journal.drainLive(liveAfter: 0)
            XCTAssertTrue(next.earlierSliceFailed)
            paths.formUnion(next.events.map(\.path))
            XCTAssertEqual(next.filteredThrough, journal.isEmpty ? 6010 : 0)
        }
        XCTAssertEqual(paths, Set(events.map(\.path)))
        XCTAssertFalse(journal.earlierSliceFailed)
    }

    func testLiveUpdateSlicesMergeNewValuesAndKeepTheFilteredCursor() throws {
        let flags = UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemModified)
        let events = (1...1_600).map { FileSystemEvent(path: "/a/\($0)", flags: flags, eventID: UInt64($0)) }
        var journal = EventJournal(rootPath: "/")
        XCTAssertNil(journal.appendLive(contentsOf: events, filteredThrough: 2_000, liveAfter: 0))
        let first = journal.drainLive(liveAfter: 0)
        XCTAssertTrue(first.isUpdateSlice)
        XCTAssertEqual(first.events.count, 512)
        XCTAssertEqual(first.filteredThrough, 0)
        let later = FileSystemEvent(path: "/a/999", flags: flags, eventID: 2_100)
        let extra = FileSystemEvent(path: "/b/new", flags: flags, eventID: 2_101)
        XCTAssertNil(journal.appendLive(contentsOf: [later, extra], filteredThrough: 2_200, liveAfter: 0))
        journal.earlierSliceFailed = true
        var result = first.events
        while !journal.isEmpty {
            let batch = journal.drainLive(liveAfter: 0)
            XCTAssertTrue(batch.isUpdateSlice)
            XCTAssertTrue(batch.earlierSliceFailed)
            XCTAssertEqual(batch.filteredThrough, journal.isEmpty ? 2_200 : 0)
            XCTAssertLessThanOrEqual(batch.events.count, 512)
            XCTAssertEqual(batch.oldestEventDate, first.oldestEventDate)
            result += batch.events
        }
        XCTAssertEqual(result.count, events.count + 1)
        XCTAssertEqual(Set(result.map(\.path)), Set((events + [extra]).map(\.path)))
        let merged = try XCTUnwrap(result.first { $0.path == later.path })
        XCTAssertEqual(merged.firstEventID, 999)
        XCTAssertEqual(merged.eventID, later.eventID)
        XCTAssertFalse(journal.slicingLive)
        XCTAssertFalse(journal.earlierSliceFailed)
    }

    func testLiveSlicesRespectMixedEventsRecoveryAndHistoryBoundaries() {
        let file = UInt32(kFSEventStreamEventFlagItemIsFile)
        let update = file | UInt32(kFSEventStreamEventFlagItemModified)
        let removal = file | UInt32(kFSEventStreamEventFlagItemRemoved)
        for flags in [update, removal] {
            let entries = (1...1_600).map { FileSystemEvent(path: "/f\($0)", flags: flags, eventID: UInt64($0)) }
            var source = EventJournal(rootPath: "/")
            source.append(contentsOf: entries)
            var replay = source, repair = source, inactive = source
            XCTAssertEqual(replay.drainLive(liveAfter: 1).events.count, entries.count)
            XCTAssertEqual(repair.drainLive(liveAfter: 0, retryPaths: ["/f800": EACCES]).events.count, entries.count)
            XCTAssertEqual(inactive.drainLive().events.count, entries.count)
            for other in [file | UInt32(kFSEventStreamEventFlagItemRenamed), UInt32(kFSEventStreamEventFlagHistoryDone),
                          UInt32(kFSEventStreamEventFlagUserDropped), UInt32(kFSEventStreamEventFlagMustScanSubDirs),
                          flags == update ? removal : update] {
                var journal = source
                XCTAssertEqual(journal.drainLive(liveAfter: 0).events.count, 512)
                let boundary = FileSystemEvent(path: "/next", flags: other, eventID: 2_001)
                XCTAssertNil(journal.appendLive(contentsOf: [boundary], filteredThrough: 2_002, liveAfter: 0))
                let rest = journal.drainLive(liveAfter: 0)
                XCTAssertTrue(journal.isEmpty)
                XCTAssertFalse(rest.isUpdateSlice)
                XCTAssertEqual(rest.filteredThrough, 2_002)
                XCTAssertTrue(rest.events.contains { $0.eventID == boundary.eventID })
            }
        }
    }

    func testLiveBurstDrainsExactPathsAndPreservesFences() throws {
        var journal = EventJournal(rootPath: "/", limit: 2)
        let mustScan = UInt32(kFSEventStreamEventFlagMustScanSubDirs)
        let done = FileSystemEvent(path: "/", flags: UInt32(kFSEventStreamEventFlagHistoryDone), eventID: 4)
        XCTAssertNil(journal.appendLive(contentsOf: [
            FileSystemEvent(path: "/a/x", flags: mustScan, eventID: 1),
            FileSystemEvent(path: "/a/y", flags: 0, eventID: 2),
            done
        ], filteredThrough: 5))
        let result = try XCTUnwrap(journal.appendLive(contentsOf: [
            FileSystemEvent(path: "/a/x", flags: 0, eventID: 6),
            FileSystemEvent(path: "/a/z", flags: 0, eventID: 7)
        ], filteredThrough: 0))
        XCTAssertEqual(result.events.map(\.path), ["/a/x", "/a/y", "/a/z", "/"])
        XCTAssertEqual(result.events.first?.flags, mustScan)
        XCTAssertEqual(result.events.first?.eventID, 6)
        XCTAssertEqual(result.events.last, done)
        XCTAssertEqual(result.filteredThrough, 5)
        XCTAssertTrue(journal.isEmpty)
        XCTAssertEqual(journal.latestEventID, 0)
    }

    func testLiveBurstWithDroppedEventsStillRequestsRecovery() throws {
        var journal = EventJournal(rootPath: "/", limit: 1)
        let dropped = UInt32(kFSEventStreamEventFlagKernelDropped)
        let result = try XCTUnwrap(journal.appendLive(contentsOf: [
            FileSystemEvent(path: "/", flags: dropped, eventID: 1),
            FileSystemEvent(path: "/a", flags: 0, eventID: 2),
            FileSystemEvent(path: "/b", flags: 0, eventID: 3)
        ], filteredThrough: 4))
        XCTAssertEqual(result.events.count, 1)
        XCTAssertEqual(result.events.first?.uncertaintyFlags, dropped)
        XCTAssertEqual(result.events.first?.eventID, 3)
        XCTAssertEqual(result.filteredThrough, 4)
        XCTAssertTrue(journal.isEmpty)
    }

    func testEventJournalPrunesKnownPathsToImmediateParent() {
        var journal = EventJournal(rootPath: "/")
        let incoming = (1...5_000).map {
            FileSystemEvent(path: "/Users/file-\($0)", flags: 0, eventID: UInt64($0))
        }
        XCTAssertTrue(journal.append(contentsOf: incoming))
        XCTAssertEqual(journal.count, 1)
        XCTAssertEqual(journal.events[0].path, "/Users")
        XCTAssertEqual(journal.events[0].eventID, 5_000)
        XCTAssertNotEqual(journal.events[0].flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs), 0)
    }

    func testEventJournalPromotesOneLevelInsteadOfJumpingToVolumeRoot() {
        var journal = EventJournal(rootPath: "/", limit: 2)
        journal.append(contentsOf: [
            FileSystemEvent(path: "/Users/example/a/one", flags: 0, eventID: 1),
            FileSystemEvent(path: "/Users/example/a/two", flags: 0, eventID: 2),
            FileSystemEvent(path: "/Users/example/b/three", flags: 0, eventID: 3),
        ])
        XCTAssertEqual(Set(journal.events.map(\.path)), ["/Users/example/a", "/Users/example/b/three"])
        XCTAssertEqual(journal.latestEventID, 3)
    }

    func testDeepReplayCompactsDescendantsBeforeItsRoot() throws {
        let root = "/wide"
        let edits = root + "/edits"
        let dir = UInt32(kFSEventStreamEventFlagItemIsDir)
        let events = (0..<4).map {
            FileSystemEvent(path: root + "/dir\($0)", flags: dir, eventID: UInt64($0 + 1))
        } + (0..<3).map {
            FileSystemEvent(path: edits + "/dir\($0)", flags: dir, eventID: UInt64($0 + 5))
        }
        var journal = EventJournal(rootPath: root, limit: 5, prefersDescendantScopes: true)
        XCTAssertTrue(journal.append(contentsOf: events))
        let compacted = try XCTUnwrap(journal.events.first { $0.path == edits })
        XCTAssertEqual(compacted.flags, UInt32(kFSEventStreamEventFlagMustScanSubDirs))
        XCTAssertEqual(compacted.firstEventID, 5)
        XCTAssertEqual(journal.events.count, 5)
        XCTAssertFalse(journal.promotedRootToDeepScan)
        XCTAssertFalse(journal.receivedRootScanHint)
    }

    func testDeepReplayFallsBackToRootWhenDirectScopesExceedItsLimit() throws {
        let root = "/wide"
        let dir = UInt32(kFSEventStreamEventFlagItemIsDir)
        var journal = EventJournal(rootPath: root, limit: 3, prefersDescendantScopes: true)
        XCTAssertTrue(journal.append(contentsOf: (1...4).map {
            FileSystemEvent(path: root + "/dir\($0)", flags: dir, eventID: UInt64($0))
        }))
        XCTAssertTrue(journal.promotedRootToDeepScan)
        XCTAssertFalse(journal.receivedRootScanHint)
        XCTAssertEqual(journal.peakPathCount, 4)
        let replay = journal.drain()
        XCTAssertEqual(replay.events.map(\.path), [root])
        let compacted = try XCTUnwrap(replay.events.first)
        XCTAssertEqual(compacted.flags, UInt32(kFSEventStreamEventFlagMustScanSubDirs))
        XCTAssertEqual(compacted.firstEventID, 1)
        XCTAssertEqual(compacted.eventID, 4)
    }

    func testEventJournalCompactionKeepsStructuralFlagsOnExistingParent() throws {
        let root = "/wide"
        let directory = root + "/moved"
        let renamed = UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemRenamed)
        let file = UInt32(kFSEventStreamEventFlagItemIsFile)
        var journal = EventJournal(rootPath: root, limit: 2)
        XCTAssertTrue(journal.append(contentsOf: [
            FileSystemEvent(path: directory, flags: renamed, eventID: 1),
            FileSystemEvent(path: directory + "/a", flags: file, eventID: 2),
            FileSystemEvent(path: directory + "/b", flags: file, eventID: 3)
        ]))
        let replay = try XCTUnwrap(journal.events.first)
        XCTAssertEqual(replay.path, directory)
        XCTAssertEqual(replay.flags, renamed)
        XCTAssertEqual(replay.firstEventID, 1)
        XCTAssertEqual(replay.eventID, 3)
    }

    func testCompactedListingDoesNotInheritOldLeafKind() throws {
        let file = UInt32(kFSEventStreamEventFlagItemIsFile)
        let rename = UInt32(kFSEventStreamEventFlagItemRenamed)
        var journal = EventJournal(rootPath: "/", limit: 4)
        XCTAssertTrue(journal.append(contentsOf: [
            FileSystemEvent(path: "/scope/replaced", flags: file | rename, eventID: 1),
            FileSystemEvent(path: "/scope/replaced/a", flags: file, eventID: 2),
            FileSystemEvent(path: "/scope/replaced/b", flags: file, eventID: 3),
            FileSystemEvent(path: "/scope/sibling", flags: file, eventID: 4),
            FileSystemEvent(path: "/other/a", flags: file, eventID: 5)
        ]))
        XCTAssertEqual(journal.events.first { $0.path == "/scope/replaced" }?.flags, rename)
        XCTAssertTrue(journal.append(contentsOf: [
            FileSystemEvent(path: "/scope/another", flags: file, eventID: 6),
            FileSystemEvent(path: "/other2/a", flags: file, eventID: 7)
        ]))
        let replay = try XCTUnwrap(journal.events.first { $0.path == "/scope" })
        XCTAssertEqual(replay.flags, UInt32(kFSEventStreamEventFlagMustScanSubDirs))
        XCTAssertEqual(replay.firstEventID, 1)
    }

    func testEventJournalExcessiveScopesFallBackToRootDeepScan() {
        var journal = EventJournal(rootPath: "/")
        journal.append(contentsOf: (1...5_000).map {
            FileSystemEvent(path: "/file-\($0)", flags: 0, eventID: UInt64($0))
        })
        XCTAssertEqual(journal.count, 1)
        XCTAssertEqual(journal.events[0].path, "/")
        XCTAssertEqual(journal.events[0].eventID, 5_000)
        XCTAssertEqual(journal.events[0].flags, UInt32(kFSEventStreamEventFlagMustScanSubDirs))
    }

    func testRepeatedOverflowDoesNotPromoteUnrelatedScopesToVolumeRoot() {
        var journal = EventJournal(rootPath: "/", limit: 4)
        journal.append(contentsOf: [FileSystemEvent(path: "/unrelated", flags: 0, eventID: 1)])
        for i in 1...12 {
            journal.append(contentsOf: [FileSystemEvent(path: "/Users/example/build/file-\(i)", flags: 0, eventID: UInt64(i + 1))])
        }
        XCTAssertTrue(journal.events.contains { $0.path == "/unrelated" && $0.flags == 0 })
        XCTAssertTrue(journal.events.contains { $0.path == "/Users/example/build" })
        XCTAssertFalse(journal.events.contains { $0.path == "/" })
        XCTAssertEqual(journal.events.map(\.eventID).max(), 13)
    }

    func testEventJournalCompactionKeepsUnicodePathsOutsideCoveredSubtree() {
        let root = "/Users/資料"
        let coveredPath = root + "/編譯"
        let sibling = root + "/編譯結果/file"
        let mustScan = UInt32(kFSEventStreamEventFlagMustScanSubDirs)
        var journal = EventJournal(rootPath: root, limit: 4)
        let coveredChildren = (1...8).map { index in
            FileSystemEvent(path: coveredPath + "/子目錄/file-\(index)", flags: 0, eventID: UInt64(index + 2))
        }

        XCTAssertTrue(journal.append(contentsOf: [
            FileSystemEvent(path: coveredPath, flags: mustScan, eventID: 1),
            FileSystemEvent(path: sibling, flags: 0, eventID: 2),
        ] + coveredChildren))
        XCTAssertEqual(Set(journal.events.map(\.path)), [coveredPath, sibling])
        XCTAssertEqual(journal.events.first { $0.path == coveredPath }?.flags, mustScan)
        XCTAssertEqual(journal.events.map(\.eventID).max(), 10)
    }

    func testFileOnlyOverflowNeedsOnlyAListingOfTheBusyDirectory() {
        var journal = EventJournal(rootPath: "/", limit: 8)
        let flags = UInt32(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsFile)
        let paths = ["/Users/example/a", "/Users/example/b"] + (0..<8).map { "/Users/example/project/build/f\($0)" }
        journal.append(contentsOf: paths.enumerated().map { FileSystemEvent(path: $0.element, flags: flags, eventID: UInt64($0.offset + 1)) })
        XCTAssertEqual(Set(journal.events.map(\.path)), ["/Users/example/a", "/Users/example/b", "/Users/example/project/build"])
        XCTAssertEqual(journal.events.first { $0.path.hasSuffix("/build") }?.flags, 0)
    }

    func testStartupDirectoryIdentitiesMatchPathBasedLookups() throws {
        let scanner = DirectoryScanner()
        for directory in try scanner.readDirectory(at: "/") where directory.kind == .directory {
            if let direct = try scanner.metadata(at: directory.path) {
                XCTAssertEqual(directory.identity, direct.identity, directory.path)
            }
        }
    }

    func testStartupDeviceCursorUsesUnixEpoch() throws {
        var root = stat()
        XCTAssertEqual(stat("/", &root), 0)
        let earlier = FSEventsGetLastEventIdForDeviceBeforeTime(root.st_dev, Date().timeIntervalSince1970 - 1)
        guard earlier > 0 else { throw XCTSkip("No startup volume event history available") }
        XCTAssertGreaterThanOrEqual(FSEventsWatcher.currentEventID(for: "/"), earlier)
    }

    func testEventJournalOverflowPreservesUnknownLossAsFullRecovery() {
        var journal = EventJournal(rootPath: "/")
        journal.append(contentsOf: (1...5_000).map {
            FileSystemEvent(path: "/Users/file-\($0)", flags: 0, eventID: UInt64($0))
        })
        journal.append(contentsOf: [
            FileSystemEvent(path: "/", flags: UInt32(kFSEventStreamEventFlagKernelDropped), eventID: 5_001)
        ])
        journal.append(contentsOf: [])
        XCTAssertTrue(journal.containsUncertainty)
        let event = journal.events[0]
        XCTAssertEqual(event.path, "/")
        XCTAssertEqual(event.eventID, 5_001)
        XCTAssertEqual(event.uncertaintyFlags, UInt32(kFSEventStreamEventFlagKernelDropped))
    }

    func testReconciliationPlannerCountsDirectAndDeepWork() {
        XCTAssertFalse(ReconciliationPlanner.shouldRebuildAll(
            recordCount: 5_000_000,
            directPathCount: 1_000,
            deepRootCount: 4,
            estimatedDeepRecords: 10_000
        ))
        XCTAssertTrue(ReconciliationPlanner.shouldRebuildAll(
            recordCount: 5_000_000,
            directPathCount: 100_000,
            deepRootCount: 0,
            estimatedDeepRecords: 0
        ))
        XCTAssertFalse(ReconciliationPlanner.shouldRebuildAll(
            recordCount: 5_163_550, directPathCount: 191, deepRootCount: 107, estimatedDeepRecords: 0
        ))
        XCTAssertTrue(ReconciliationPlanner.shouldRebuildAll(
            recordCount: 64, directPathCount: 0, deepRootCount: 32, estimatedDeepRecords: 0
        ))
        XCTAssertTrue(ReconciliationPlanner.shouldRebuildAll(
            recordCount: 5_000_000, directPathCount: 191, deepRootCount: 107, estimatedDeepRecords: 3_000_000
        ))
    }

    func testManyIndependentDeepRootsEscalateToOneFullRebuild() throws {
        let store = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        let controller = IndexController(rootPath: temporaryDirectory.path, store: store)
        var events: [FileSystemEvent] = []
        for index in 0..<32 {
            let directory = temporaryDirectory.appendingPathComponent("directory-\(index)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("current".utf8).write(to: directory.appendingPathComponent("file.txt"))
            events.append(FileSystemEvent(
                path: directory.path,
                flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs),
                eventID: UInt64(index + 1)
            ))
        }

        controller.process(events)
        XCTAssertEqual(controller.currentStatus().recoveryCount, 1)
        let fresh = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        XCTAssertEqual(store.records, fresh.records)
        XCTAssertEqual(store.totals, fresh.totals)
    }

    func testScanHonorsCancellationAfterCurrentDirectory() throws {
        var didRead = false
        XCTAssertThrowsError(try scanner.scan(
            root: temporaryDirectory.path,
            shouldStop: { didRead },
            onRoot: { _ in },
            onBatch: { _, _ in didRead = true }
        )) { error in
            guard case ScanError.cancelled = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertTrue(didRead)
    }

    func testScanDirectoryDelayPacesDirectories() throws {
        for index in 0..<3 {
            try FileManager.default.createDirectory(
                at: temporaryDirectory.appendingPathComponent("folder-\(index)"),
                withIntermediateDirectories: true
            )
        }
        let started = ContinuousClock.now
        _ = try scanner.scan(root: temporaryDirectory.path, directoryDelay: 0.02, onRoot: { _ in }, onBatch: { _, _ in })
        XCTAssertGreaterThanOrEqual(started.duration(to: .now).timeInterval, 0.06)
    }

    func testVolumeBoundaryUsesFilesystemDevice() throws {
        XCTAssertTrue(scanner.isSameVolume(temporaryDirectory.path, as: temporaryDirectory.path))
        guard !scanner.isSameVolume("/dev", as: temporaryDirectory.path) else {
            throw XCTSkip("This environment does not expose a separate device at /dev")
        }
        XCTAssertFalse(scanner.isSameVolume("/dev", as: temporaryDirectory.path))
    }
}
