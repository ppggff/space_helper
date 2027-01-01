import XCTest
@testable import SpaceHelperCore

final class NamedChildrenTests: XCTestCase {
    private let snapshots = SnapshotStore()
    private let root = "/r"

    private func item(_ path: String, id: UInt64, bytes: UInt64 = 1, directory: Bool = false) -> FileMetadata {
        FileMetadata(path: path, identity: FileIdentity(deviceID: 1, fileID: id), physicalDeviceID: 1,
                     kind: directory ? .directory : .file, logicalSize: bytes, allocatedSize: bytes,
                     dataAllocatedSize: bytes, linkCount: 1, cloneID: nil, cloneReferenceCount: 0,
                     flags: 0, extendedFlags: 0, modificationSeconds: 1, modificationNanoseconds: 0)
    }

    /// Reads the records back from a file, so that their names are in blocks.
    private func saved(_ records: [FileMetadata]) throws -> () throws -> IndexStore {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("index.shidx")
        let store = IndexStore(rootPath: root, records: records, lastEventID: 1)
        try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: nil), to: url)
        return { [snapshots] in snapshots.store(from: try snapshots.load(from: url)) }
    }

    func testIdleIndexReleasesInodesAndReadsMultipleBlocksWithoutLosingChanges() throws {
        var rows = [item(root, id: 1, directory: true)]
        for i in 0..<70_000 { rows.append(item("/r/f\(i)", id: UInt64(i) + 10)) }
        let reopen = try saved(rows)
        let store = try reopen()
        let before = store.residentIndexUsage
        XCTAssertGreaterThan(before["inodes"]!, 0)
        let changed = item("/r/new", id: 999_999)
        XCTAssertTrue(store.insert(changed))
        store.trimIdleIndex()
        XCTAssertEqual(store.residentIndexUsage["inodes"], 0)
        XCTAssertEqual(store.residentIndexUsage["decoded"], 0)
        for i in [1, 32_769, 69_999] {
            XCTAssertEqual(store.identity(atPath: "/r/f\(i)")?.fileID, UInt64(i) + 10)
        }
        XCTAssertEqual(store.identity(atPath: changed.path), changed.identity)
        XCTAssertEqual(store.residentIndexUsage["inodes"], 0)
        XCTAssertGreaterThan(store.residentIndexUsage["inodePages"]!, 0)
        XCTAssertLessThanOrEqual(store.residentIndexUsage["inodePages"]!, 8 * 1024 * 1024)
        let expected = try reopen()
        XCTAssertTrue(expected.insert(changed))
        XCTAssertTrue(store.hasSameContent(as: expected))
        store.trimIdleIndex()
        XCTAssertEqual(store.residentIndexUsage["inodePages"], 0)
        XCTAssertEqual(store.residentIndexUsage["decoded"], 0)
    }

    /// Applies one batch like the index controller.
    private func apply(_ batch: [String: FileMetadata?], to store: IndexStore, finding: Bool) {
        let ordered = batch.map { (path: $0.key, metadata: $0.value) }
            .sorted { ($0.path.utf8.count, $0.path) < ($1.path.utf8.count, $1.path) }
        if finding { store.findNamedChildren(ordered.map(\.path)) }
        let previous = store.prepareUpdates(ordered) { $0.metadata }
        var siblings: IndexStore.EventParent?
        for (path, metadata) in ordered {
            guard let metadata else { continue }
            _ = store.applyEvent(metadata, parentPath: PathRules.parentOfNormalizedPath(path), siblings: &siblings, previous: previous)
        }
        store.removeBatch(ordered.filter { $0.metadata == nil }.map(\.path))
    }

    func testComparisonJournalCountsOnlyItsRootsAndKeepsTheSaveJournalIndependent() throws {
        let dirs = [root, "/r/a", "/r/b", "/r/a2"].enumerated().map {
            item($0.element, id: UInt64($0.offset + 1), directory: true)
        }
        let file = item("/r/b/file", id: 5)
        let store = IndexStore(rootPath: root, records: dirs + [file], lastEventID: 17)
        let roots = ["/r/a", "/r/b"]
        let saving = store.beginSaveChanges()
        let (frozen, concurrent) = store.beginSubtreeComparison(covering: Set(roots))
        let differences = frozen.beginSaveChanges()
        let replacement = IndexStore(rootPath: root, records: dirs + [file])
        let transient = item("/r/a2/new", id: 10)
        for _ in 0..<8_193 {
            XCTAssertTrue(store.insert(transient))
            XCTAssertTrue(store.remove(at: transient.path))
        }
        XCTAssertFalse(saving.isValid)
        XCTAssertTrue(store.insert(transient))
        XCTAssertTrue(concurrent.isValid)
        XCTAssertEqual(concurrent.work, 0)
        XCTAssertTrue(store.apply(item(file.path, id: 5, bytes: 13)))
        XCTAssertTrue(store.insert(item("/r/a/temporary", id: 20)))
        XCTAssertEqual(concurrent.work, 2)
        XCTAssertTrue(frozen.reconcileSubtrees(from: replacement, at: roots, whileRecording: differences))
        XCTAssertTrue(store.installComparedSubtrees(from: replacement, at: roots, differences: differences, concurrent: concurrent,
                                                   onFallback: { XCTFail("Unexpected fallback \($0)") }))
        XCTAssertEqual(store.record(at: transient.path), transient)
        XCTAssertEqual(store.record(at: file.path), file)
        XCTAssertNil(store.record(at: "/r/a/temporary"))
        XCTAssertEqual(store.lastEventID, 17)
    }

    func testScopedComparisonTracksBothEndsOfMovesAndStructuralAncestors() throws {
        let dirs = [root, "/r/parent", "/r/parent/scope", "/r/other"].enumerated().map {
            item($0.element, id: UInt64($0.offset + 1), directory: true)
        }
        let file = item("/r/parent/scope/file", id: 6)
        let store = IndexStore(rootPath: root, records: dirs + [file])
        let roots = ["/r/parent/scope"]
        let (frozen, concurrent) = store.beginSubtreeComparison(covering: Set(roots))
        let differences = frozen.beginSaveChanges()
        let outside = file.replacing(path: "/r/other/file")
        XCTAssertTrue(store.move(from: file.path, to: outside.path, metadata: outside))
        XCTAssertTrue(store.move(from: outside.path, to: file.path, metadata: file))
        XCTAssertEqual(concurrent.count, 2)
        let moved = dirs[1].replacing(path: "/r/moved")
        XCTAssertTrue(store.move(from: dirs[1].path, to: moved.path, metadata: moved))
        XCTAssertTrue(store.move(from: moved.path, to: dirs[1].path, metadata: dirs[1]))
        XCTAssertEqual(concurrent.count, 4)
        var fallback: IndexStore.SubtreeInstallFallback?
        XCTAssertTrue(store.installComparedSubtrees(from: frozen, at: roots, differences: differences, concurrent: concurrent,
                                                   onFallback: { fallback = $0 }))
        XCTAssertEqual(fallback, .ancestorMutation)
        XCTAssertTrue(store.hasSameContent(as: frozen))
    }

    func testMappedSubtreePreparationPreservesOrderAndUsesCurrentRows() throws {
        let roots = ["/r/a", "/r/b", "/r/c"]
        var input = ([root] + roots).enumerated().map { item($0.element, id: UInt64($0.offset + 1), directory: true) }
        for i in 0..<36_000 {
            input.append(item(roots[i % 3] + "/f\(i)", id: 10 + UInt64(i)))
        }
        let store = try saved(input)()
        let prior = item("/r/b/f1", id: 11, bytes: 94)
        XCTAssertTrue(store.apply(prior))
        let (frozen, concurrent) = store.beginSubtreeComparison(covering: Set(roots))
        let differences = frozen.beginSaveChanges()
        // The first root pulls a file from a later root. That name is reused
        // for a different inode before the comparison finishes.
        var scanned = Array(input.prefix(4))
        scanned.append(item("/r/a/moved", id: 12, bytes: 7))
        scanned.append(item("/r/c/f2", id: 50_000, bytes: 42))
        scanned.append(item("/r/b/f1", id: 11, bytes: 3))
        // Exercise the batched name lookup with both removals and inserts,
        // including a file becoming a directory.
        scanned.append(item("/r/a/f3", id: 50_001, directory: true))
        scanned.append(item("/r/a/f3/new", id: 50_002))
        for i in 0..<80 {
            scanned.append(item(roots[i % 3] + "/new-\(i)", id: UInt64(60_000 + i), bytes: 2))
        }
        scanned.append(contentsOf: input.dropFirst(88).reversed())
        let replacement = IndexStore(rootPath: root, records: scanned)
        XCTAssertTrue(frozen.reconcileSubtrees(from: replacement, at: roots, whileRecording: differences))
        XCTAssertGreaterThan(differences.count, 100)
        XCTAssertTrue(frozen.hasSameContent(as: replacement))
        let queue = IndexQueue(label: "test.scattered-subtrees", qos: .utility)
        XCTAssertTrue(queue.sync {
            store.installComparedSubtrees(from: replacement, at: roots, differences: differences, concurrent: concurrent,
                                          on: queue, onFallback: { XCTFail("Unexpected fallback \($0)") })
        })
        XCTAssertTrue(store.hasSameContent(as: replacement))
        XCTAssertEqual(store.totals, replacement.totals)
        XCTAssertTrue(store.remove(at: "/r/a/f3/new"))
        XCTAssertTrue(store.apply(item("/r/a/f3", id: 70_000)))
        XCTAssertEqual(store.kind(at: "/r/a/f3"), .file)
        XCTAssertNil(store.kind(at: "/r/a/f3/new"))
    }

    func testComparisonCannotUseAFilteredJournalForDifferentRoots() throws {
        let folders = [root, "/r/a", "/r/b"].enumerated().map {
            item($0.element, id: UInt64($0.offset + 1), directory: true)
        }
        let store = IndexStore(rootPath: root, records: folders)
        let (frozen, concurrent) = store.beginSubtreeComparison(covering: ["/r/a"])
        let differences = frozen.beginSaveChanges()
        XCTAssertTrue(store.insert(item("/r/b/stale", id: 99)))
        XCTAssertEqual(concurrent.count, 0)
        var fallback: IndexStore.SubtreeInstallFallback?
        XCTAssertTrue(store.installComparedSubtrees(from: frozen, at: ["/r/b"], differences: differences,
                                                   concurrent: concurrent, onFallback: { fallback = $0 }))
        XCTAssertEqual(fallback, .comparisonReplaced)
        XCTAssertTrue(store.hasSameContent(as: frozen))
    }

    func testBatchesGiveTheSameIndexAsSeparateLookups() throws {
        var generator = SplitMix(state: 7)
        func next(_ limit: Int) -> Int { Int(generator.next() % UInt64(limit)) }
        var records = [item(root, id: 1, directory: true)]
        var folders = [root]
        for index in 0..<60 {
            let path = folders[next(folders.count)] + "/d\(index)"
            folders.append(path)
            records.append(item(path, id: UInt64(10 + index), directory: true))
        }
        // Children of one directory are far apart, as after months of changes.
        for index in 0..<6_000 { records.append(item(folders[index % folders.count] + "/f\(index / folders.count)", id: UInt64(1_000 + index))) }
        let open = try saved(records)
        let actual = try open(), expected = try open()
        var identifier: UInt64 = 100_000
        for round in 0..<40 {
            var batch: [String: FileMetadata?] = [:]
            for _ in 0..<200 {
                let folder = folders[next(folders.count)]
                let path = folder + "/f\(next(140))"
                switch next(10) {
                case 0...3:
                    let id = expected.record(at: path)?.identity.fileID
                    batch[path] = item(path, id: id ?? { identifier += 1; return identifier }(), bytes: UInt64(1 + next(9)))
                case 4, 5: batch[path] = .some(nil)
                case 6:
                    identifier += 1
                    batch[path] = item(path, id: identifier)
                case 7:
                    // A rename reports both paths.
                    let target = folders[next(folders.count)] + "/moved\(next(140))"
                    if let source = expected.record(at: path) {
                        batch[path] = .some(nil)
                        batch[target] = item(target, id: source.identity.fileID, bytes: source.allocatedSize)
                    }
                case 8 where round.isMultiple(of: 5) && folder != root: batch[folder] = .some(nil)
                case 9:
                    identifier += 1
                    let parent = folder + "/new\(next(4))"
                    batch[parent] = item(parent, id: identifier, directory: true)
                    identifier += 1
                    batch[parent + "/child"] = item(parent + "/child", id: identifier)
                default: break
                }
            }
            apply(batch, to: expected, finding: false)
            apply(batch, to: actual, finding: true)
            // The known rows have to stay right until the batch forgets them.
            for path in batch.keys {
                XCTAssertEqual(actual.record(at: path), expected.record(at: path), "\(round) \(path)")
            }
            actual.forgetNamedChildren()
            XCTAssertTrue(actual.hasSameContent(as: expected), "\(round)")
            for folder in folders { XCTAssertEqual(actual.totals(at: folder), expected.totals(at: folder), "\(round) \(folder)") }
        }
    }

    func testRepeatedBatchInvalidatesCachedHitsAndMissesBetweenEvents() throws {
        let files = (0..<64).map { item("/r/a/f\($0)", id: UInt64(100 + $0)) }
        let store = try saved([item(root, id: 1, directory: true), item("/r/a", id: 2, directory: true),
                               item("/r/b", id: 3, directory: true)] + files)()
        let paths = files.map(\.path) + ["/r/a/new", "/r/b/f0"]
        for _ in 0..<2 {
            store.findNamedChildren(paths)
            XCTAssertNil(store.record(at: "/r/a/new"))
            XCTAssertEqual(store.record(at: files[0].path)?.identity.fileID, 100)
            store.forgetNamedChildren()
        }
        XCTAssertTrue(store.apply(item("/r/b/f0", id: 100)))
        XCTAssertTrue(store.remove(at: files[1].path))
        XCTAssertTrue(store.apply(item("/r/a/new", id: 600)))
        store.findNamedChildren(paths)
        XCTAssertNil(store.record(at: files[0].path))
        XCTAssertNil(store.record(at: files[1].path))
        XCTAssertEqual(store.record(at: "/r/b/f0")?.identity.fileID, 100)
        XCTAssertEqual(store.record(at: "/r/a/new")?.identity.fileID, 600)
        store.forgetNamedChildren()
        XCTAssertTrue(store.remove(at: "/r/a"))
        XCTAssertTrue(store.apply(item("/r/a", id: 700, directory: true)))
        store.findNamedChildren(paths)
        XCTAssertNil(store.record(at: "/r/a/new"))
        XCTAssertNil(store.record(at: files[2].path))
        store.forgetNamedChildren()
    }

    func testKnownChildrenFollowInsertionsRemovalsAndMoves() throws {
        let files = (0..<64).map { item("/r/a/f\($0)", id: UInt64(100 + $0)) }
        let store = try saved([item(root, id: 1, directory: true), item("/r/a", id: 2, directory: true),
                               item("/r/b", id: 3, directory: true)] + files)()
        store.findNamedChildren(files.map(\.path) + ["/r/a/new", "/r/b/f1", "/elsewhere", root])
        XCTAssertNil(store.record(at: "/r/a/new"))
        XCTAssertTrue(store.apply(item("/r/a/new", id: 500, bytes: 7)))
        XCTAssertEqual(store.record(at: "/r/a/new")?.allocatedSize, 7)
        XCTAssertTrue(store.remove(at: "/r/a/f0"))
        XCTAssertNil(store.record(at: "/r/a/f0"))
        XCTAssertTrue(store.apply(item("/r/b/f1", id: 101)))
        XCTAssertNil(store.record(at: "/r/a/f1"))
        XCTAssertEqual(store.record(at: "/r/b/f1")?.identity.fileID, 101)
        XCTAssertTrue(store.remove(at: "/r/a"))
        XCTAssertNil(store.record(at: "/r/a/f2"))
        XCTAssertTrue(store.apply(item("/r/a", id: 600, directory: true)))
        XCTAssertNil(store.record(at: "/r/a/f2"))
        XCTAssertTrue(store.apply(item("/r/a/f2", id: 102)))
        XCTAssertNotNil(store.record(at: "/r/a/f2"))
    }

    func testListingPrefetchUsesLiveMembershipAndIgnoresReplacedRowsAndBases() throws {
        let a = "/r/a", b = "/r/b"
        var records = [item(root, id: 1, directory: true), item(a, id: 2, directory: true),
                       item(b, id: 3, directory: true)]
        for i in 0..<36_000 {
            records.append(item((i % 4 == 0 ? a : b) + "/f\(i)", id: UInt64(10 + i)))
        }
        let open = try saved(records)
        let actual = try open(), reference = try open()
        XCTAssertTrue(actual.hasWideMappedDirectory(at: a, minimum: 4096))
        XCTAssertNil(actual.listingInput(at: a, limit: 8192))
        let input = try XCTUnwrap(actual.listingInput(at: a, limit: 16_384))
        let cancelled = ScanCancellation()
        cancelled.cancel()
        XCTAssertNil(input.prepare(cancellation: cancelled))
        let histories = [SpaceActivity(root: root), SpaceActivity(root: root)]
        for (store, history) in zip([actual, reference], histories) {
            store.activity = history
            XCTAssertTrue(store.apply(item(a + "/f4", id: 14, bytes: 2048)))
            XCTAssertTrue(store.move(from: a + "/f8", to: b + "/moved", metadata: item(b + "/moved", id: 18)))
            XCTAssertTrue(store.apply(item(a + "/f8", id: 60_000, bytes: 256)))
            XCTAssertTrue(store.remove(at: a + "/f12"))
        }
        let rows = try XCTUnwrap(input.prepare(cancellation: ScanCancellation()))
        XCTAssertEqual(rows.count, 9_000)
        var listing = (0..<36_000).compactMap { i -> FileMetadata? in
            guard i % 4 == 0, i != 12, i % 20 != 0 else { return nil }
            return item(a + "/f\(i)", id: i == 8 ? 60_000 : UInt64(10 + i), bytes: i == 4 ? 4096 : 1)
        }
        listing.append(item(a + "/incoming", id: 18, bytes: 3))
        func reconcile(_ store: IndexStore, prepared: IndexStore.ListingRows?) throws {
            let owner = store.beginActivityBatch(source: .live)
            defer { store.finishActivityBatch(owner) }
            try store.reconcileChildren(of: a, with: listing, prepared: prepared, didRemove: { _ in },
                                        needsDeepScan: { _ in XCTFail() })
        }
        try reconcile(actual, prepared: rows)
        try reconcile(reference, prepared: nil)
        XCTAssertTrue(actual.hasSameContent(as: reference))
        XCTAssertEqual(actual.totals(at: root), reference.totals(at: root))
        for byPath in [false, true] {
            let reports = histories.map { $0.report(directory: root, interval: 3600, byPath: byPath) }
            XCTAssertEqual(reports[0].net, reports[1].net)
            XCTAssertEqual(reports[0].children, reports[1].children)
        }
        // Row numbers in an unrelated replacement can name completely different files.
        let replacement = try saved([item(root, id: 1, directory: true), item(a, id: 2, directory: true),
                                     item(b, id: 3, directory: true), item(a + "/old", id: 4, bytes: 65_536)])()
        let untouched = try XCTUnwrap(replacement.totals(at: a))
        listing = [item(a + "/old", id: 4, bytes: 65_536)]
        try reconcile(replacement, prepared: rows)
        XCTAssertEqual(replacement.totals(at: a), untouched)
        XCTAssertEqual(replacement.recordCount, 4)
    }

    func testSmallScatteredBatchesMatchIndividualLookupsAfterMovesAndNameReuse() throws {
        var records = [item(root, id: 1, directory: true)]
        for i in 0..<32 {
            records.append(item("/r/d\(i)", id: UInt64(2 + i), directory: true))
        }
        // Interleave the siblings of each folder across more name blocks
        // than the cache can retain, without creating real files.
        let leaf = String(repeating: "x", count: 72)
        for i in 0..<520 {
            for d in 0..<32 {
                records.append(item("/r/d\(d)/\(leaf)-\(i)", id: UInt64(100 + 32 * i + d)))
            }
        }
        records.append(item("/r/d0/café", id: 40_000))
        let open = try saved(records)
        let actual = try open(), reference = try open()
        XCTAssertGreaterThan(try XCTUnwrap(actual.base).nameByteCount,
                             BinaryColumn.names.blockBytes * MappedBinaryBase.cachedBlocksPerColumn)
        for count in [2, 6, 12, 18, 28, 31, 32] {
            var batch: [String: FileMetadata?] = [:]
            for d in 0..<count {
                let path = "/r/d\(d)/\(leaf)-\(count)"
                switch d % 3 {
                case 0: batch[path] = .some(nil)
                case 1:
                    let original = try XCTUnwrap(reference.record(at: "/r/d\(d - 1)/\(leaf)-\(count)"))
                    batch[path] = item(path, id: original.identity.fileID, bytes: 22)
                default: batch[path] = item(path, id: UInt64(50_000 + count * 100 + d))
                }
            }
            apply(batch, to: actual, finding: true)
            actual.forgetNamedChildren()
            apply(batch, to: reference, finding: false)
            XCTAssertTrue(actual.hasSameContent(as: reference))
            XCTAssertEqual(actual.totals(at: root), reference.totals(at: root))
        }
        actual.findNamedChildren(["/r/d0/cafe\u{301}", "/r/d1/empty"])
        XCTAssertEqual(actual.record(at: "/r/d0/café")?.identity.fileID, 40_000)
        XCTAssertNil(actual.record(at: "/r/d1/empty"))
        XCTAssertTrue(actual.apply(item("/r/d1/empty", id: 40_000)))
        XCTAssertNil(actual.record(at: "/r/d0/café"))
        XCTAssertEqual(actual.record(at: "/r/d1/empty")?.identity.fileID, 40_000)
        actual.forgetNamedChildren()
    }

    func testWideMappedDirectoriesKeepExactNamesAcrossBatchesAndMoves() throws {
        let a = "/r/a", b = "/r/b"
        var records = [item(root, id: 1, directory: true), item(a, id: 2, directory: true),
                       item(b, id: 3, directory: true)]
        for i in 0..<750 {
            records.append(item(a + "/file-\(i)", id: UInt64(10 + i)))
            records.append(item(b + "/file-\(i)", id: UInt64(1_000 + i)))
        }
        records.append(item(a + "/café", id: 3_000))
        let actual = try saved(records)()
        let reference = IndexStore(rootPath: root, records: records)
        let names = (0..<80).flatMap { [a + "/file-\($0)", b + "/missing-\($0)"] }
        for _ in 0..<2 {
            actual.findNamedChildren(names + [a + "/cafe\u{301}"])
            for name in names { XCTAssertEqual(actual.record(at: name), reference.record(at: name)) }
            XCTAssertEqual(actual.record(at: a + "/cafe\u{301}")?.identity.fileID, 3_000)
            actual.forgetNamedChildren()
        }
        for store in [actual, reference] {
            XCTAssertTrue(store.remove(at: a + "/file-2"))
            XCTAssertTrue(store.apply(item(a + "/file-2", id: 3_002, bytes: 17)))
            XCTAssertTrue(store.move(from: a + "/file-3", to: b + "/moved", metadata: item(b + "/moved", id: 13)))
            for i in 0..<600 { XCTAssertTrue(store.insert(item(b + "/added-\(i)", id: UInt64(4_000 + i)))) }
        }
        XCTAssertEqual(actual.record(at: a + "/file-2")?.identity.fileID, 3_002)
        XCTAssertNil(actual.record(at: a + "/file-3"))
        XCTAssertEqual(actual.record(at: b + "/moved")?.identity.fileID, 13)
        XCTAssertEqual(actual.record(at: b + "/added-599")?.identity.fileID, 4_599)
        XCTAssertTrue(actual.hasSameContent(as: reference))
        XCTAssertEqual(actual.totals(at: root), reference.totals(at: root))

        let listing = reference.directoryContents(at: b).map(\.metadata).filter { $0.name != "added-599" }
        try actual.reconcileChildren(of: b, with: listing, didRemove: { _ in }, needsDeepScan: { _ in XCTFail() })
        XCTAssertNil(actual.record(at: b + "/added-599"))
        XCTAssertTrue(actual.remove(at: a))
        XCTAssertTrue(actual.apply(item(a, id: 10_000, directory: true)))
        XCTAssertNil(actual.record(at: a + "/file-2"))
    }

    func testCompactDirectoryDropsAmbiguousKeysAndEvictsByCapacity() throws {
        var cache = CompactChildLookups()
        let names = Dictionary(uniqueKeysWithValues: (0..<700).map { ("name-\($0)", UInt32($0)) })
        cache.retain(names, for: 7)
        XCTAssertEqual(cache.lookup(7)?.rows["name-1".hashValue], 1)
        for i in 0..<64 { cache.remember("name-\(i)", id: UInt32(i), in: 7) }
        XCTAssertLessThanOrEqual(try XCTUnwrap(cache.lookup(7)).verified.count, CompactChildLookups.verifiedLimit)
        XCTAssertEqual(cache.lookup(7)?.verified[63], "name-63")
        cache.remove("name-63", from: 7)
        XCTAssertNil(cache.lookup(7)?.verified[63])
        // A duplicate name and a hash collision must both abandon the shortcut.
        cache.insert(701, named: "name-1", in: 7)
        XCTAssertFalse(cache.contains(7))

        var rows = try XCTUnwrap(CompactChildLookups.makeRows(count: names.count))
        for (name, id) in names { XCTAssertNil(rows.updateValue(id, forKey: name.hashValue)) }
        let capacity = CompactChildLookups.capacityLimit / rows.capacity
        for i in 0..<capacity { cache.install(rows, for: UInt32(i)) }
        XCTAssertNotNil(cache.lookup(0))
        cache.install(rows, for: UInt32(capacity))
        XCTAssertTrue(cache.contains(0))
        XCTAssertFalse(cache.contains(1))
        for i in 700..<2_000 { cache.insert(UInt32(i), named: "name-\(i)", in: 0) }
        XCTAssertEqual(cache.lookup(0)?.rows["name-1999".hashValue], 1_999)
        cache.remove("name-1999", from: 0)
        XCTAssertNil(cache.lookup(0)?.rows["name-1999".hashValue])
    }

    func testFoldedKeyCollisionInvalidatesDirectoryAndGrowthKeepsUpperBits() throws {
        var rows = try XCTUnwrap(CompactChildLookups.makeRows(count: 512))
        let high = 1 << 40
        for i in 0..<1024 { XCTAssertNil(rows.updateValue(UInt32(i), forKey: high + i)) }
        for i in 0..<1024 {
            XCTAssertNil(rows[i])
            XCTAssertEqual(rows[high + i], UInt32(i))
        }
        let key = "different".hashValue
        let alias = key ^ (1 << 48) ^ 1
        XCTAssertNotEqual(key, alias)
        var collision = try XCTUnwrap(CompactChildLookups.makeRows(count: 512))
        XCTAssertNil(collision.updateValue(42, forKey: alias))
        XCTAssertEqual(collision[key], 42)
        var cache = CompactChildLookups()
        cache.install(collision, for: 7)
        cache.insert(43, named: "different", in: 7)
        XCTAssertFalse(cache.contains(7))
    }

    func testLookupCountersSeparateColdRowsFromRotatingNames() throws {
        let dir = "/r/wide"
        let records = [item(root, id: 1, directory: true), item(dir, id: 2, directory: true)]
            + (0..<1024).map { item(dir + "/file-\($0)", id: UInt64(10 + $0)) }
        let store = try saved(records)()
        let first = store.findNamedChildren((0..<64).map { dir + "/file-\($0)" })
        XCTAssertGreaterThanOrEqual(first.coldRows, 1024)
        store.forgetNamedChildren()
        let next = store.findNamedChildren((64..<128).map { dir + "/file-\($0)" })
        XCTAssertEqual(next.coldRows, 0)
        XCTAssertEqual(next.compactDirectories, 1)
        for i in 64..<128 { XCTAssertEqual(store.record(at: dir + "/file-\(i)")?.identity.fileID, UInt64(i + 10)) }
        store.forgetNamedChildren()
    }

    func testGroupedAncestorsLeavesAndMissesStayDistinctAfterReuse() throws {
        let dirs = ["/r", "/r/a", "/r/b", "/r/a/子", "/r/b/子", "/r/é"]
        var records = dirs.enumerated().map { item($0.element, id: UInt64($0.offset + 1), directory: true) }
        for (dir, parent) in dirs.enumerated() {
            for i in 0..<80 {
                records.append(item(parent + "/file-\(i)", id: UInt64(1_000 + 100 * dir + i)))
            }
        }
        let reopen = try saved(records)
        let batch = try reopen(), individual = try reopen()
        let paths = records.map(\.path) + ["/r/子", "/r/absent/file-1", "/r/a/file-0/child", "/r/a/子/missing",
                                          "/r/b/子/file-3", "/r/e\u{301}/file-31", "/r/é/file-32", "/r-other/file-1"]
        for requests in [paths, Array(paths.reversed()), paths + paths] {
            batch.findNamedChildren(requests)
            for path in requests {
                XCTAssertEqual(batch.identity(atPath: path), individual.identity(atPath: path))
            }
            batch.forgetNamedChildren()
        }
    }

    func testNarrowRowsPromoteAcrossWraparoundAndKeepFrozenCopies() throws {
        var rows = try XCTUnwrap(CompactChildLookups.makeRows(count: 512))
        let size = rows.capacity / 9 * 10
        let keys = (1...6).map { $0 * size - 1 }
        XCTAssertNil(rows.updateValue(0, forKey: keys[0]))
        XCTAssertNil(rows.updateValue(0xff_fffe, forKey: keys[1]))
        let narrow = rows
        XCTAssertEqual(narrow.payloadBytes, size * 8)
        let ids: [UInt32] = [0xff_ffff, 0x100_0000, 0x127f_ffff, 0x7fff_ffff]
        for (k, id) in zip(keys.dropFirst(2), ids) { XCTAssertNil(rows.updateValue(id, forKey: k)) }
        let frozen = rows
        XCTAssertEqual(rows.payloadBytes, size * 9)
        XCTAssertEqual(rows.removeValue(forKey: keys[0]), 0)
        XCTAssertEqual(rows.removeValue(forKey: keys[1]), 0xff_fffe)
        for (k, id) in zip(keys.dropFirst(2), ids) {
            XCTAssertEqual(rows[k], id)
            XCTAssertNil(narrow[k])
            XCTAssertEqual(frozen[k], id)
        }
        for i in 0..<1200 { XCTAssertNil(rows.updateValue(UInt32(i), forKey: 40_000 + i)) }
        for (k, id) in zip(keys.dropFirst(2), ids) { XCTAssertEqual(rows.removeValue(forKey: k), id) }
        XCTAssertEqual(frozen[keys[0]], 0)
        XCTAssertEqual(frozen[keys[1]], 0xff_fffe)
    }

    func testLargeLookupKeepsUpperKeyByteAndChargesBothExtensions() throws {
        let key = 17
        let alias = key ^ (1 << 40) ^ (1 << 16)
        var small = try XCTUnwrap(CompactChildLookups.makeRows(count: 2_000))
        XCTAssertNil(small.updateValue(42, forKey: alias))
        XCTAssertEqual(small.updateValue(43, forKey: key), 42)
        var rows = try XCTUnwrap(CompactChildLookups.makeRows(count: 70_000))
        let width = rows.capacity / 9 * 10
        XCTAssertEqual(rows.payloadBytes, width * 9)
        XCTAssertNil(rows.updateValue(10, forKey: alias))
        XCTAssertNil(rows.updateValue(0x01ff_ffff, forKey: key))
        XCTAssertEqual(rows.payloadBytes, width * 10)
        let capacity = rows.capacity
        for i in 0..<capacity { XCTAssertNil(rows.updateValue(UInt32(i), forKey: 1_000_000 + i)) }
        XCTAssertGreaterThan(rows.capacity, capacity)
        XCTAssertEqual(rows.removeValue(forKey: alias), 10)
        XCTAssertEqual(rows[key], 0x01ff_ffff)
        var cache = CompactChildLookups()
        for i in 0..<100 { cache.install(rows, for: UInt32(i)) }
        XCTAssertLessThanOrEqual(cache.payloadBytes, 48 * 1024 * 1024)
        XCTAssertFalse(cache.contains(0))
        XCTAssertEqual(cache.lookup(99)?.rows[key], 0x01ff_ffff)
    }

    func testPromotionWithDuplicateDropsEntryWithoutLeakingItsCharge() throws {
        let name = "test"
        let alias = name.hashValue ^ (1 << 40) ^ (1 << 16)
        var rows = try XCTUnwrap(CompactChildLookups.makeRows(count: 18_000))
        XCTAssertNil(rows.updateValue(13, forKey: alias))
        var cache = CompactChildLookups()
        for _ in 0..<16 {
            cache.install(rows, for: 1)
            cache.insert(0x1ff_ffff, named: name, in: 1)
            XCTAssertFalse(cache.contains(1))
        }
        for i in 0..<350 { cache.install(rows, for: UInt32(i)) }
        XCTAssertLessThanOrEqual(cache.payloadBytes, 48 * 1024 * 1024)
        XCTAssertNotNil(cache.lookup(349))
    }

    func testPackedSlotPreservesEveryKeyWordAndHighRowBitsAcrossCopies() throws {
        XCTAssertEqual(CompactChildLookups.Rows.slotBytes, 8)
        var rows = try XCTUnwrap(CompactChildLookups.makeRows(count: 12_000))
        let keys = [0, 0xffff, 0xffff_0000, 0xffff_0000_0000, 0xffff_ffff_ffff]
        for (i, key) in keys.enumerated() {
            XCTAssertNil(rows.updateValue(UInt32(Int32.max) - UInt32(i), forKey: key))
        }
        let frozen = rows
        for (i, key) in keys.enumerated() {
            let id = UInt32(Int32.max) - UInt32(i)
            XCTAssertEqual(rows.updateValue(UInt32(i), forKey: key), id)
            XCTAssertEqual(rows.removeValue(forKey: key), UInt32(i))
            XCTAssertNil(rows[key])
            XCTAssertEqual(frozen[key], id)
        }
    }

    func testWideColdBatchKeepsParentsAndNamesAcrossTrimmingAndMutations() throws {
        let width = 36_000
        var records = [item(root, id: 1, directory: true)]
        for group in 0..<2 {
            let dir = "/r/dir-\(group)"
            records.append(item(dir, id: UInt64(2 + group), directory: true))
            for i in 0..<width {
                records.append(item(dir + "/文件-\(i)", id: UInt64(10 + group * width + i)))
            }
        }
        let store = try saved(records)()
        let requests = (0..<80).map { "/r/dir-\($0 % 2)/文件-\($0 * 449)" }
        func verify() {
            for (i, path) in requests.enumerated() {
                XCTAssertEqual(store.identity(atPath: path)?.fileID, UInt64(10 + i % 2 * width + i * 449))
            }
        }
        let cold = store.findNamedChildren(requests)
        XCTAssertGreaterThanOrEqual(cold.coldRows, 2 * width)
        verify()
        store.forgetNamedChildren()
        let populated = store.residentIndexUsage
        // Two directories, 5% growth room and one empty slot per ten.
        let slotCount = (width + width / 20 + 8) / 9 * 10
        XCTAssertEqual(populated["compactLookups"], 2 * slotCount * 8)
        XCTAssertGreaterThan(populated["directoryRanks"]!, 0)
        let changed = "/r/dir-1/文件-0"
        XCTAssertTrue(store.remove(at: changed))
        XCTAssertTrue(store.insert(item(changed, id: 999_999)))
        XCTAssertGreaterThan(store.residentIndexUsage["appendedAttributes"]!, 0)
        store.trimIdleIndex()
        XCTAssertEqual(store.residentIndexUsage["compactLookups"], 0)
        XCTAssertEqual(store.residentIndexUsage["fullLookupEntries"], 0)
        XCTAssertGreaterThanOrEqual(store.findNamedChildren(requests + [changed]).coldRows, 2 * width)
        verify()
        XCTAssertEqual(store.identity(atPath: changed)?.fileID, 999_999)
        store.forgetNamedChildren()
    }

    func testFrozenWideLookupSurvivesWriterDeletionGrowthAndEviction() throws {
        var writer = try XCTUnwrap(CompactChildLookups.makeRows(count: 32_768))
        let count = writer.capacity
        for i in 0..<count { XCTAssertNil(writer.updateValue(UInt32(i), forKey: i)) }
        var cache = CompactChildLookups()
        cache.install(writer, for: 1)
        let frozen = try XCTUnwrap(cache.lookup(1))
        XCTAssertEqual(cache.payloadBytes, count / 9 * 10 * CompactChildLookups.Rows.slotBytes)
        cache.remove(1)
        XCTAssertEqual(cache.payloadBytes, 0)
        for i in stride(from: 0, to: count, by: 3) {
            XCTAssertEqual(writer.removeValue(forKey: i), UInt32(i))
        }
        for i in count..<(2 * count) { XCTAssertNil(writer.updateValue(UInt32(i), forKey: i)) }
        XCTAssertGreaterThan(writer.capacity, count)
        for i in 0..<count {
            XCTAssertEqual(frozen.rows[i], UInt32(i))
            XCTAssertNil(frozen.rows[i + count])
            XCTAssertEqual(writer[i], i.isMultiple(of: 3) ? nil : UInt32(i))
            XCTAssertEqual(writer[i + count], UInt32(i + count))
        }
    }

    func testCompactRowsKeepFoldedKeysAndTerminateUnderDeletionChurn() throws {
        var rows = try XCTUnwrap(CompactChildLookups.makeRows(count: 512))
        let original = rows
        var full = original
        for key in 0..<original.capacity { XCTAssertNil(full.updateValue(UInt32(key), forKey: key)) }
        XCTAssertEqual(full.updateValue(999, forKey: 0), 0)
        XCTAssertEqual(full.capacity, original.capacity, "A duplicate must not grow the table before eviction")
        XCTAssertEqual(full[0], 999)
        var expected: [Int: UInt32] = [:]
        // Exercise wraparound, negative hashes and long chains sharing a slot.
        let width = rows.capacity / 9 * 10
        let keys = [Int.min, Int.max, -1, 0] + (1...128).map { $0 * width - 1 }
        for round in 0..<20 {
            for (offset, key) in keys.enumerated() {
                let id = UInt32(round * 1_000 + offset)
                XCTAssertEqual(rows.updateValue(id, forKey: key), expected.updateValue(id, forKey: key))
            }
            for (offset, key) in keys.enumerated() where offset % 3 != round % 3 {
                XCTAssertEqual(rows.removeValue(forKey: key), expected.removeValue(forKey: key))
                XCTAssertNil(rows.removeValue(forKey: key))
            }
            XCTAssertEqual(rows.count, expected.count)
            for key in keys {
                XCTAssertEqual(rows[key], expected[key])
                XCTAssertNil(original[key])
            }
        }
        XCTAssertEqual(rows.capacity, original.capacity)
    }

    func testCompactLookupsKeepAWideFanOutAfterGrowth() throws {
        // Several thousand siblings per directory. Use shared storage here
        // to exercise the real capacity accounting without a huge fixture.
        var rows = try XCTUnwrap(CompactChildLookups.makeRows(count: 6_000))
        for id in 0..<6_500 { XCTAssertNil(rows.updateValue(UInt32(id), forKey: id)) }
        var cache = CompactChildLookups()
        for parent in 0...256 { cache.install(rows, for: UInt32(parent)) }
        for parent in 0...256 {
            XCTAssertEqual(cache.lookup(UInt32(parent))?.rows[6_499], 6_499)
        }
    }

    func testCompactLookupsRetainScatteredSiblingsWithinByteBudget() throws {
        // One batch can touch nearly every parent. Losing even a few
        // tables forces the next batch to decode hundreds of thousands of names.
        var rows = try XCTUnwrap(CompactChildLookups.makeRows(count: 15_400))
        for id in 0..<15_700 { XCTAssertNil(rows.updateValue(UInt32(id), forKey: id)) }
        var cache = CompactChildLookups()
        for parent in 0..<256 { cache.install(rows, for: UInt32(parent)) }
        for parent in 0..<256 {
            XCTAssertEqual(cache.lookup(UInt32(parent))?.rows[15_699], 15_699)
        }
        let slots = CompactChildLookups.capacityLimit / 9 * 10
        XCTAssertLessThanOrEqual(slots * CompactChildLookups.Rows.slotBytes, 48 * 1024 * 1024)
        XCTAssertNil(CompactChildLookups.makeRows(count: 513, budget: 513))
    }

    func testReplacingEveryChildDoesNotGrowOrBreakProbeChains() throws {
        var rows = try XCTUnwrap(CompactChildLookups.makeRows(count: 1_024))
        let capacity = rows.capacity
        let width = capacity / 9 * 10
        // Several home slots share each cluster, including one that wraps.
        func key(_ i: Int) -> Int { (i * 17 % width) / 5 * 5 + i * width + 4 }
        for i in 0..<capacity { XCTAssertNil(rows.updateValue(UInt32(i), forKey: key(i))) }
        for i in 0..<(3 * capacity) {
            XCTAssertEqual(rows.removeValue(forKey: key(i)), UInt32(i))
            XCTAssertNil(rows[key(i)])
            let replacement = capacity + i
            XCTAssertNil(rows.updateValue(UInt32(replacement), forKey: key(replacement)))
            XCTAssertEqual(rows[key(i + 1)], UInt32(i + 1))
        }
        XCTAssertEqual(rows.capacity, capacity)
        XCTAssertEqual(rows.count, capacity)
        for i in (3 * capacity)..<(4 * capacity) { XCTAssertEqual(rows[key(i)], UInt32(i)) }
    }

    func testListingReaderMatchesStoredRowsAcrossBlocksAndOverrides() throws {
        let rootRow = item(root, id: 1, directory: true)
        var files: [FileMetadata] = []
        for i in 0..<9_000 {
            let value = UInt64(10 + i)
            files.append(FileMetadata(path: "/r/f\(i)", identity: .init(deviceID: 1, fileID: value),
                physicalDeviceID: 2, kind: .file, logicalSize: value + 12, allocatedSize: value,
                dataAllocatedSize: value - 1, linkCount: 1, cloneID: i % 2 == 0 ? nil : value + 100_000,
                cloneReferenceCount: i % 2 == 0 ? 0 : 2, flags: UInt32(i), extendedFlags: 0,
                modificationSeconds: 100, modificationNanoseconds: Int64(i)))
        }
        let open = try saved([rootRow] + files)
        let store = try open()
        let revision = store.revision
        func compare(_ listing: [FileMetadata]) throws {
            try store.reconcileChildren(of: root, with: listing, didRemove: { _ in XCTFail() },
                                        needsDeepScan: { _ in XCTFail() })
        }
        try compare(files.reversed())
        XCTAssertEqual(store.revision, revision)
        files[17] = item(files[17].path, id: 200_000, bytes: 8_192)
        XCTAssertTrue(store.apply(files[17]))
        let updated = store.revision
        try compare(files)
        XCTAssertEqual(store.revision, updated)
        XCTAssertEqual(store.record(at: files[17].path), files[17])
    }

    func testFullNameLookupSurvivesShrinkingToASmallDirectory() throws {
        let files = (0..<4_096).map { item("/r/file-\($0)", id: UInt64(10 + $0)) }
        let directory = item(root, id: 1, directory: true)
        let store = try saved([directory] + files)()
        XCTAssertEqual(store.record(at: files[0].path), files[0])
        store.removeBatch(files.dropFirst(8).map(\.path))
        XCTAssertNil(store.record(at: files[8].path))
        XCTAssertTrue(store.insert(files[8]))
        for file in files.prefix(9) { XCTAssertEqual(store.record(at: file.path), file) }
        XCTAssertTrue(store.hasSameContent(as: IndexStore(rootPath: root, records: [directory] + files.prefix(9))))
    }

    func testOversizedDirectoryCanGrowReconcileAndShrinkAcrossLookupBudgets() throws {
        var records = [item(root, id: 1, directory: true)]
        for i in 0..<65_536 { records.append(item("/r/f\(i)", id: UInt64(i + 2))) }
        let open = try saved(records)
        let store = try open()
        XCTAssertNotNil(store.record(at: "/r/f1"))
        let tail = item("/r/added", id: 100_000)
        XCTAssertTrue(store.insert(tail))
        XCTAssertEqual(store.record(at: tail.path), tail)
        var listing = Array(records.dropFirst())
        listing.append(tail)
        try store.reconcileChildren(of: root, with: listing, didRemove: { _ in XCTFail() }, needsDeepScan: { _ in XCTFail() })
        XCTAssertEqual(store.record(at: tail.path), tail)
        XCTAssertNil(store.record(at: "/r/absent"))
        XCTAssertTrue(store.remove(at: tail.path))
        XCTAssertNil(store.record(at: tail.path))
        XCTAssertTrue(store.hasSameContent(as: try open()))
    }

    func testColdOrderedNamesReassembleUTF8AcrossDecodeWindows() throws {
        let leaf = String(repeating: "盘", count: 76)
        var records = [item(root, id: 1, directory: true)]
        for i in 0..<12_000 {
            records.append(item("/r/\(leaf)-\(i)", id: UInt64(i + 2)))
        }
        let store = try saved(records)()
        let base = try XCTUnwrap(store.base)
        XCTAssertGreaterThan(base.nameByteCount, 9 * SnapshotBlock.byteLimit)
        store.trimIdleIndex()
        let rows = (0..<UInt32(base.recordCount)).filter { $0 != base.rootID }
        base.withOrderedNames(rows) { read in
            for row in rows {
                let index = Int(base.value(.fileIDs, row, as: UInt64.self)) - 1
                XCTAssertEqual(read(row), records[index].name)
            }
        }
    }

    func testBatchedActivityLookupsRespectMovesAndNewlyCreatedNames() throws {
        let files = (0..<1_024).map { item("/r/file-\($0)", id: UInt64(10 + $0)) }
        let store = try saved([item(root, id: 1, directory: true)] + files)()
        let paths = files.reversed().map(\.path) + ["/r/moved", "/r/new"]
        store.findNamedChildren(paths)
        store.forgetNamedChildren()
        let parent = try XCTUnwrap(store.activityRoot(at: root))
        store.prepareActivityChildren(paths[...], of: parent)
        for file in files { XCTAssertEqual(store.activityChild(file.path, of: parent)?.kind, .file) }
        XCTAssertNil(store.activityChild("/r/moved", of: parent))
        XCTAssertNil(store.activityChild("/r/new", of: parent))

        let moved = files[1].replacing(path: "/r/moved")
        XCTAssertTrue(store.move(from: files[1].path, to: moved.path, metadata: moved))
        XCTAssertTrue(store.remove(at: files[2].path))
        XCTAssertTrue(store.insert(item("/r/new", id: 2_000, directory: true)))
        store.prepareActivityChildren(paths[...], of: parent)
        XCTAssertNil(store.activityChild(files[1].path, of: parent))
        XCTAssertNil(store.activityChild(files[2].path, of: parent))
        XCTAssertEqual(store.activityChild(moved.path, of: parent)?.kind, .file)
        XCTAssertEqual(store.activityChild("/r/new", of: parent)?.kind, .directory)
    }

    func testFirstOfSeveralRowsWithTheSameNameWins() throws {
        let files = (0..<64).map { item("/r/a/f\($0)", id: UInt64(100 + $0)) }
        let twins = (0..<8).map { item("/r/a/f\($0)", id: UInt64(300 + $0), bytes: 9) }
        let open = try saved([item(root, id: 1, directory: true), item("/r/a", id: 2, directory: true)] + files + twins)
        let actual = try open(), expected = try open()
        actual.findNamedChildren(files.map(\.path))
        for removal in 0..<3 {
            for file in files { XCTAssertEqual(actual.record(at: file.path), expected.record(at: file.path), "\(removal)") }
            for file in files.prefix(8) { XCTAssertEqual(actual.remove(at: file.path), expected.remove(at: file.path)) }
        }
        actual.forgetNamedChildren()
        XCTAssertNil(actual.record(at: "/r/a/f0"))
        XCTAssertTrue(actual.hasSameContent(as: expected))
    }

    /// Batches in changing directories fill the cache of lookups and displace the oldest.
    func testBatchesOverMoreDirectoriesThanTheCacheHolds() throws {
        var records = [item(root, id: 1, directory: true)]
        for folder in 0..<600 {
            records.append(item("/r/d\(folder)", id: UInt64(10 + folder), directory: true))
            for file in 0..<40 { records.append(item("/r/d\(folder)/f\(file)", id: UInt64(1_000 + folder * 40 + file))) }
        }
        let open = try saved(records)
        let actual = try open(), expected = try open()
        for (round, folders) in [0..<200, 150..<400, 0..<600, 350..<600, 0..<100].enumerated() {
            var batch: [String: FileMetadata?] = [:]
            for folder in folders {
                let id = UInt64(1_000 + folder * 40 + round)
                batch["/r/d\(folder)/f\(round)"] = item("/r/d\(folder)/f\(round)", id: id, bytes: UInt64(2 + round))
                batch["/r/d\(folder)/f\(30 + round)"] = .some(nil)
            }
            apply(batch, to: expected, finding: false)
            apply(batch, to: actual, finding: true)
            actual.forgetNamedChildren()
            XCTAssertTrue(actual.hasSameContent(as: expected), "\(round)")
        }
    }

    /// Presentation reads run at every pause, so all totals have to match the rows.
    func testInstallingAScanPausesBetweenCompleteChanges() throws {
        func tree(_ generation: Int) -> [FileMetadata] {
            var records = [item(root, id: 1, directory: true)]
            for folder in 0..<12 where (folder + generation) % 7 != 0 {
                let path = "/r/d\(folder)"
                records.append(item(path, id: UInt64(10 + folder), directory: true))
                for file in 0..<150 where (file + generation) % 5 != 0 {
                    records.append(item("\(path)/f\(file)", id: UInt64(1_000 * (folder + 1) + file), bytes: UInt64(1 + (file * generation) % 3)))
                }
            }
            return records
        }
        let store = try saved(tree(1))()
        let replacement = IndexStore(rootPath: root, records: tree(2), lastEventID: 1)
        var pauses = 0
        XCTAssertTrue(store.reconcileSubtree(from: replacement, at: root) {
            pauses += 1
            var bytes: Int64 = 0, files: Int64 = 0
            for folder in 0..<12 {
                let rows = store.directoryContents(at: "/r/d\(folder)")
                let sum = rows.reduce(Int64(0)) { $0 + Int64($1.metadata.allocatedSize) }
                if !rows.isEmpty { XCTAssertEqual(store.totals(at: "/r/d\(folder)")?.allocatedSize, sum) }
                bytes += sum
                files += Int64(rows.count)
            }
            XCTAssertEqual(store.totals(at: root)?.allocatedSize, bytes)
            XCTAssertEqual(store.totals(at: root)?.fileCount, files)
        })
        XCTAssertGreaterThan(pauses, 10)
        XCTAssertTrue(store.hasSameContent(as: replacement))
        XCTAssertEqual(store.totals(at: root), replacement.totals(at: root))
    }
}

private struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
