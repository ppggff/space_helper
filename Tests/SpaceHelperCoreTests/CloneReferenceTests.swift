import Darwin
import XCTest
@testable import SpaceHelperCore

final class CloneReferenceTests: XCTestCase {
    private func row(_ path: String, _ inode: UInt64, family: UInt64? = nil, refs: UInt32 = 1,
                     links: UInt32 = 1, bytes: UInt64 = 12_000, device: Int32 = 1, flags: UInt64 = 0) -> FileMetadata {
        let size = family == nil ? 0 : bytes
        return FileMetadata(path: path, identity: .init(deviceID: device, fileID: inode), physicalDeviceID: 1,
            kind: family == nil ? .directory : .file, logicalSize: size, allocatedSize: size, dataAllocatedSize: size,
            linkCount: links, cloneID: family, cloneReferenceCount: refs, flags: 0, extendedFlags: flags,
            modificationSeconds: 0, modificationNanoseconds: 0)
    }

    private func makeStore(_ extra: [FileMetadata] = []) -> IndexStore {
        IndexStore(rootPath: "/r", records: [row("/r", 1), row("/r/a", 2), row("/r/b", 3),
            row("/r/a/original", 10, family: 10)] + extra)
    }

    private func check(_ store: IndexStore, at path: String = "/r", line: UInt = #line) throws {
        let total = try XCTUnwrap(store.totals(at: path), line: line)
        var sum = DirectoryTotals.directory
        for child in store.directoryContents(at: path) {
            if child.metadata.kind == .directory { try check(store, at: child.id, line: line) }
            sum = sum + (child.totals ?? .file(child.metadata))
        }
        XCTAssertEqual(total.uniqueAllocatedSize, sum.uniqueAllocatedSize, path, line: line)
        XCTAssertEqual(total.allocatedSize, sum.allocatedSize, path, line: line)
        XCTAssertEqual(total.freeableSize, sum.freeableSize, path, line: line)
        XCTAssertGreaterThanOrEqual(total.uniqueAllocatedSize, 0, line: line)
        XCTAssertGreaterThanOrEqual(total.freeableSize, 0, line: line)
    }

    func testInlineAndSpilledMembersMatchSwapRemovalWithFrozenReaders() {
        var rows = CloneReferences.Members.empty
        var expected = [UInt32]()
        for i in 0..<4096 {
            let id = UInt32(i * 31)
            rows.append(id)
            expected.append(id)
        }
        let frozen = rows
        let original = expected
        while !expected.isEmpty {
            let index = (expected.count * 73 / 97 + 17) % expected.count
            let row = expected[index]
            expected.swapAt(index, expected.count - 1)
            expected.removeLast()
            XCTAssertTrue(rows.detach(row))
            XCTAssertFalse(rows.detach(row))
            XCTAssertEqual(rows.count, expected.count)
            if expected.count < 8 || expected.count % 128 == 0 { XCTAssertEqual(Array(rows), expected) }
        }
        XCTAssertEqual(Array(frozen), original)
        for id: UInt32 in [0, .max - 1, 32] { rows.append(id) }
        let snapshot = rows
        XCTAssertTrue(rows.detach(0))
        XCTAssertEqual(Array(rows), [32, UInt32.max - 1])
        XCTAssertEqual(Array(snapshot), [0, UInt32.max - 1, 32])
    }

    func testPackedDirectoryAdjustmentsPreserveSignedAmountsMovesAndCopies() {
        var values = CloneProjection.DirectoryAdjustments()
        var reference = [UInt32: Int64]()
        for i in 0..<80_001 {
            let row = UInt32(i * 3)
            let amount = Int64(i + 1) * (i.isMultiple(of: 2) ? -65537 : 131071)
            values[row] = amount
            reference[row] = amount
        }
        let before = values.payloadBytes
        values.pack()
        XCTAssertLessThan(values.payloadBytes, before)
        let frozen = values
        let expected = reference
        for i: UInt32 in [0, 1, 30, 31, 32, 33, 63, 65, 240_000, 240_001, 240_512, .max] {
            XCTAssertEqual(values.removeValue(forKey: i), reference.removeValue(forKey: i))
            XCTAssertNil(values[i])
            values[i] = .min
            reference[i] = .min
        }
        values.pack()
        for row in UInt32(0)...240_512 {
            XCTAssertEqual(values[row], reference[row])
            XCTAssertEqual(frozen[row], expected[row])
        }
        XCTAssertNil(frozen[.max])
        XCTAssertEqual(values[.max], .min)
    }

    func testSparseAdjustmentsDoNotAllocateByLargestRow() {
        var values = CloneProjection.DirectoryAdjustments()
        for i in 0..<32_768 { values[UInt32(i)] = Int64(i + 1) }
        values[.max] = .max
        let bytes = values.payloadBytes
        values.pack()
        XCTAssertEqual(values.payloadBytes, bytes)
        XCTAssertEqual(values[.max], .max)
    }

    func testRestoreSamplesOneOf750AndPreservesRawRowsAndHistory() throws {
        let store = makeStore((1...749).map { row("/r/b/\($0)", UInt64(10 + $0), family: 10, refs: UInt32($0 + 1)) })
        let history = SpaceActivity(root: "/r")
        history.record(["/r/a/original": 12_000], source: .live)
        store.activity = history
        let revision = store.revision, historyRevision = history.persistenceRevision
        let raw = store.totals(at: "/r")
        let before = store.copyForSnapshot()
        XCTAssertEqual(store.activeNameSearch("original").results.first?.metadata.cloneReferenceCount, 1)
        let token = store.trackDirectoryPage(at: "/r/a")
        let (copy, changes) = store.beginCloneBuild()
        var samples = 0
        XCTAssertTrue(copy.buildCloneReferences { path in
            samples += 1
            return store.record(at: path)?.replacing(path: path, clones: 751, extendedFlags: 0)
        })
        XCTAssertTrue(store.installCloneBuild(from: copy, changes: changes))
        XCTAssertEqual(samples, 1)
        XCTAssertEqual(store.activeNameSearch("original").results.first?.metadata.cloneReferenceCount, 751)
        XCTAssertNil(store.directoryRowChanges(at: "/r/a", since: token))
        XCTAssertEqual(store.record(at: "/r/a/original")?.cloneReferenceCount, 751)
        XCTAssertEqual(store.totals(at: "/r")?.uniqueAllocatedSize, 750 * (12_000 / 751))
        XCTAssertEqual(store.totals(at: "/r")?.allocatedSize, 750 * 12_000)
        XCTAssertEqual(store.totals(at: "/r")?.freeableSize, 0)
        XCTAssertEqual(store.copyForSnapshot().totals(at: "/r"), raw)
        XCTAssertTrue(store.hasSameContent(as: before))
        XCTAssertEqual(store.revision, revision)
        XCTAssertEqual(history.persistenceRevision, historyRevision)
        XCTAssertEqual(history.report(directory: "/r", interval: 604_800).net, 12_000)
        try check(store)
    }

    func testBirthRemovalAndLateObservationNeverBecomeSiblingHistory() throws {
        let store = makeStore()
        let history = SpaceActivity(root: "/r")
        store.activity = history
        XCTAssertTrue(store.buildCloneReferences { _ in XCTFail("no shared files"); return nil })
        XCTAssertTrue(store.insert(row("/r/b/copy", 11, family: 10, refs: 2)))
        XCTAssertEqual(store.totals(at: "/r/a")?.uniqueAllocatedSize, 6000)
        let frozen = store.copyForSnapshot(includingEstimates: true)
        let references = try XCTUnwrap(store.cloneReferences)
        XCTAssertTrue(store.remove(at: "/r/b/copy"))
        let old = try XCTUnwrap(references.requests(in: store, limit: 1).first)
        XCTAssertTrue(store.insert(row("/r/b/new", 12, family: 10, refs: 3)))
        references.accept([(old, .init(1))], in: store)
        XCTAssertEqual(store.record(at: "/r/a/original")?.cloneReferenceCount, 3)
        XCTAssertEqual(store.totals(at: "/r")?.uniqueAllocatedSize, 8000)
        XCTAssertEqual(frozen.totals(at: "/r")?.uniqueAllocatedSize, 12_000)
        XCTAssertEqual(frozen.totals(at: "/r/a")?.uniqueAllocatedSize, 6000)
        XCTAssertTrue(store.remove(at: "/r/b"))
        let revision = history.persistenceRevision
        let last = try XCTUnwrap(references.requests(in: store, limit: 1).first)
        references.accept([(last, last.read { self.row($0, 10, family: 10, flags: UInt64(EF_MAY_SHARE_BLOCKS)) })], in: store)
        XCTAssertEqual(store.totals(at: "/r")?.uniqueAllocatedSize, 12_000)
        XCTAssertEqual(store.totals(at: "/r")?.freeableSize, 0)
        XCTAssertEqual(history.persistenceRevision, revision)
        XCTAssertEqual(history.report(directory: "/r", interval: 604_800).net, 0)
        XCTAssertEqual(history.report(directory: "/r/a", interval: 604_800, byPath: true).net, 0)
        try check(store)
    }

    func testCloneBuildReplaysAdjacentMovesAcrossHintWindows() throws {
        let n = 4_208
        let entries = (0..<n).map { i in
            row("/r/a/item-\(i)", UInt64(100 + i), family: UInt64(100 + i / 2), refs: 2)
        }
        let store = makeStore(entries)
        let (copy, changes) = store.beginCloneBuild()
        XCTAssertTrue(copy.buildCloneReferences { _ in nil })
        // Some sources do not exist until earlier mutations in this very
        // window. Others share an original predecessor with a removed row.
        let first = entries[0]
        XCTAssertTrue(store.move(from: first.path, to: "/r/b/temp", metadata: first.replacing(path: "/r/b/temp")))
        XCTAssertTrue(store.remove(at: entries[1].path))
        for i in (2..<n).reversed() {
            let target = (i.isMultiple(of: 3) ? "/r/a/new-" : "/r/b/new-") + String(i)
            XCTAssertTrue(store.move(from: entries[i].path, to: target, metadata: entries[i].replacing(path: target)))
            if i == n - 20 {
                XCTAssertTrue(store.move(from: "/r/b/temp", to: "/r/b/final", metadata: first.replacing(path: "/r/b/final")))
            }
        }
        XCTAssertTrue(store.installCloneBuild(from: copy, changes: changes))
        XCTAssertTrue(copy.hasSameContent(as: store))
        let fresh = IndexStore(rootPath: "/r", records: Array(store.records.values))
        XCTAssertTrue(fresh.buildCloneReferences { _ in nil })
        for path in ["/r", "/r/a", "/r/b"] {
            XCTAssertEqual(store.totals(at: path), fresh.totals(at: path))
            XCTAssertEqual(store.directoryContents(at: path), copy.directoryContents(at: path))
        }
        XCTAssertEqual(store.record(at: "/r/b/final")?.identity, first.identity)
    }

    func testReplayAndMovesKeepDirectoryCorrectionsUnderTheRightParent() throws {
        let store = makeStore([row("/r/b/copy", 11, family: 10, refs: 2)])
        let (scratch, changes) = store.beginCloneBuild()
        XCTAssertTrue(scratch.buildCloneReferences { path in store.record(at: path)?.replacing(path: path, clones: 3, extendedFlags: 0) })
        XCTAssertTrue(store.move(from: "/r/a", to: "/r/b/a", metadata: row("/r/b/a", 2)))
        XCTAssertTrue(store.insert(row("/r/b/extra", 12, family: 10, refs: 4)))
        XCTAssertTrue(store.installCloneBuild(from: scratch, changes: changes))
        XCTAssertEqual(store.totals(at: "/r/b")?.uniqueAllocatedSize, 9000)
        XCTAssertEqual(store.record(at: "/r/b/a/original")?.cloneReferenceCount, 4)
        try check(store)
        XCTAssertTrue(store.move(from: "/r/b/copy", to: "/r/b/a/moved",
                                 metadata: row("/r/b/a/moved", 11, family: 10, refs: 3)))
        XCTAssertEqual(store.totals(at: "/r/b/a")?.uniqueAllocatedSize, 8000)
        try check(store)
        XCTAssertTrue(store.apply(row("/r/b/a/moved", 11, family: 987, flags: UInt64(EF_MAY_SHARE_BLOCKS))))
        let references = try XCTUnwrap(store.cloneReferences)
        let request = try XCTUnwrap(references.requests(in: store, limit: 1).first)
        references.accept([(request, .init(2))], in: store)
        XCTAssertEqual(store.totals(at: "/r/b/a")?.uniqueAllocatedSize, 18_000)
        try check(store)
        XCTAssertTrue(store.remove(at: "/r/b/a"))
        XCTAssertEqual(store.totals(at: "/r")?.uniqueAllocatedSize, 6000)
        try check(store)
    }

    func testHardLinksAndOtherDevicesAreNotExtraCloneInodes() throws {
        let store = makeStore([row("/r/b/first", 11, family: 10, refs: 2, links: 2),
                               row("/r/b/second", 11, family: 10, refs: 2, links: 2),
                               row("/r/b/other", 11, family: 10, refs: 7, device: 2)])
        XCTAssertTrue(store.buildCloneReferences { path in
            guard let file = store.record(at: path) else { return nil }
            return file.identity.deviceID == 2 ? self.row(path, 111, family: 10, device: 2) :
                file.replacing(path: path, clones: 4, extendedFlags: 0)
        })
        XCTAssertEqual(store.totals(at: "/r/a")?.uniqueAllocatedSize, 3000)
        XCTAssertEqual(store.record(at: "/r/b/other")?.cloneReferenceCount, 7)
        XCTAssertEqual(store.totals(at: "/r/b")?.uniqueAllocatedSize, 3000 + 12_000 / 7)
        try check(store)
    }

    func testHardLinkAndCloneCountsChangeTogetherAtMostOncePerRow() throws {
        let store = makeStore([row("/r/b/alias", 10, family: 10, links: 7)])
        XCTAssertTrue(store.buildCloneReferences { self.row($0, 10, family: 10, links: 2) })
        XCTAssertEqual(store.record(at: "/r/a/original")?.linkCount, 2)
        XCTAssertEqual(store.totals(at: "/r/a")?.uniqueAllocatedSize, 6000)
        XCTAssertEqual(store.totals(at: "/r/b")?.uniqueAllocatedSize, 6000)
        XCTAssertTrue(store.insert(row("/r/b/clone", 12, family: 10, refs: 2)))
        XCTAssertEqual(store.totals(at: "/r")?.uniqueAllocatedSize, 12_000)
        XCTAssertEqual(store.totals(at: "/r/a")?.uniqueAllocatedSize, 3000)
        try check(store)
        let history = SpaceActivity(root: "/r")
        store.activity = history
        let batch = store.beginActivityBatch(source: .live)
        XCTAssertTrue(store.insert(row("/r/b/third", 10, family: 10, refs: 2, links: 3)))
        XCTAssertTrue(store.insert(row("/r/a/clone2", 13, family: 10, refs: 3)))
        store.finishActivityBatch(batch)
        XCTAssertEqual(store.totals(at: "/r/a")?.uniqueAllocatedSize, 5333)
        XCTAssertEqual(store.totals(at: "/r")?.uniqueAllocatedSize, 11_999)
        try check(store)
        XCTAssertTrue(store.remove(at: "/r/b/alias"))
        let refs = try XCTUnwrap(store.cloneReferences)
        let requests = refs.requests(in: store, limit: 4)
        refs.accept(requests.map { request in
            (request, request.read { path in self.row(path, request.identity.fileID, family: 10, refs: 3, links: 2) })
        }, in: store)
        XCTAssertEqual(store.totals(at: "/r")?.uniqueAllocatedSize, 12_000)
        try check(store)
    }

    func testOfflineViewUsesOnlyRecordedEvidenceAndKeepsTheOriginalRows() throws {
        let store = makeStore([row("/r/b/copy", 11, family: 10, refs: 4)])
        try store.prepareStoredAllocationEstimates()
        XCTAssertEqual(store.record(at: "/r/a/original")?.cloneReferenceCount, 4)
        XCTAssertEqual(store.totals(at: "/r")?.uniqueAllocatedSize, 6000)
        XCTAssertEqual(store.indexedRecord(at: "/r/a/original")?.cloneReferenceCount, 1)
        XCTAssertNil(store.cloneReferences)
        try check(store)
    }

    func testEqualRawObservationCanCorrectASiblingEstimate() throws {
        let copy = row("/r/b/copy", 11, family: 10, refs: 3)
        let store = makeStore([copy])
        let history = SpaceActivity(root: "/r")
        store.activity = history
        let revision = store.revision, activityRevision = history.persistenceRevision
        XCTAssertTrue(store.buildCloneReferences { path in
            store.indexedRecord(at: path)?.replacing(path: path, clones: 2, extendedFlags: 0)
        })
        XCTAssertEqual(store.record(at: "/r/a/original")?.cloneReferenceCount, 2)
        XCTAssertTrue(store.apply(copy))
        XCTAssertEqual(store.record(at: "/r/a/original")?.cloneReferenceCount, 3)
        XCTAssertEqual(store.revision, revision)
        XCTAssertEqual(history.persistenceRevision, activityRevision)
        try check(store)
    }

    func testRepeatedBurstsAndRewritesMatchARebuiltTreeAndOriginalHistory() throws {
        let folders = [row("/r", 1), row("/r/a", 2), row("/r/b", 3)]
        let store = IndexStore(rootPath: "/r", records: folders)
        let control = IndexStore(rootPath: "/r", records: folders)
        let observed = SpaceActivity(root: "/r"), baseline = SpaceActivity(root: "/r")
        store.activity = observed
        control.activity = baseline
        XCTAssertTrue(store.buildCloneReferences { _ in nil })
        let refs = try XCTUnwrap(store.cloneReferences)
        var live = [String: UInt64](), inodes = [UInt64: UInt64]()
        func item(_ path: String) -> FileMetadata? {
            guard let inode = live[path], let family = inodes[inode] else { return nil }
            let members = live.values.filter { inodes[$0] == family }
            let clones = Set(members).count
            let links = members.filter { $0 == inode }.count
            return row(path, inode, family: family, refs: UInt32(clones), links: UInt32(links), bytes: 12_000 + family % 3)
        }
        var sequence: UInt64 = 42
        func choose(_ limit: Int) -> Int {
            sequence = sequence &* 6_364_136_223_846_793_005 &+ 1
            return Int((sequence >> 32) % UInt64(limit))
        }
        for burst in 0..<40 {
            let first = store.beginActivityBatch(source: .live), second = control.beginActivityBatch(source: .live)
            for i in 0..<5 {
                let next = UInt64(100 + burst * 5 + i)
                let path = "/r/\(choose(2) == 0 ? "a" : "b")/\(next)"
                let prior = live.keys.sorted()
                let source = prior.isEmpty ? nil : prior[choose(prior.count)]
                let op = choose(6)
                if let source, let inode = live[source], op == 0 {
                    live[source] = nil
                    XCTAssertTrue(store.remove(at: source))
                    XCTAssertTrue(control.remove(at: source))
                    if !live.values.contains(inode) { inodes[inode] = nil }
                } else if let source, let inode = live[source], op == 1 {
                    live[source] = nil
                    live[path] = inode
                    let updated = try XCTUnwrap(item(path))
                    XCTAssertTrue(store.move(from: source, to: path, metadata: updated))
                    XCTAssertTrue(control.move(from: source, to: path, metadata: updated))
                } else if let source, let inode = live[source], op == 2,
                          live.values.filter({ $0 == inode }).count == 1 {
                    inodes[inode] = next + 1000
                    let updated = try XCTUnwrap(item(source))
                    XCTAssertTrue(store.apply(updated))
                    XCTAssertTrue(control.apply(updated))
                } else {
                    if let source, let inode = live[source], op == 3 {
                        live[path] = inode
                    } else {
                        live[path] = next
                        inodes[next] = source.flatMap { live[$0] }.flatMap { inodes[$0] } ?? next
                    }
                    let inserted = try XCTUnwrap(item(path))
                    XCTAssertTrue(store.insert(inserted))
                    XCTAssertTrue(control.insert(inserted))
                }
            }
            store.finishActivityBatch(first)
            control.finishActivityBatch(second)
            let pending = refs.requests(in: store, limit: 1024)
            refs.accept(pending.map { ($0, $0.read(item)) }, in: store)
            try check(store)
            let expected = IndexStore(rootPath: "/r", records: folders + live.keys.compactMap(item))
            for path in ["/r", "/r/a", "/r/b"] {
                XCTAssertEqual(store.totals(at: path), expected.totals(at: path), "batch \(burst) at \(path)")
                for byPath in [false, true] {
                    let a = observed.report(directory: path, interval: 604_800, byPath: byPath)
                    let b = baseline.report(directory: path, interval: 604_800, byPath: byPath)
                    XCTAssertEqual(a.net, b.net)
                    XCTAssertEqual(a.children, b.children)
                }
            }
        }
    }

    func testStartupReplayReweightsEachFamilyOnce() throws {
        let bytes: UInt64 = 1 << 30
        let store = IndexStore(rootPath: "/r", records: [row("/r", 1), row("/r/1", 10, family: 10, bytes: bytes)])
        let (prepared, changes) = store.beginCloneBuild()
        XCTAssertTrue(prepared.buildCloneReferences { _ in nil })
        for index in 2...750 {
            XCTAssertTrue(store.insert(row("/r/\(index)", UInt64(index + 9), family: 10, refs: UInt32(index), bytes: bytes)))
        }
        XCTAssertTrue(store.installCloneBuild(from: prepared, changes: changes))
        XCTAssertEqual(prepared.presentationRevision, prepared.revision + 1)
        XCTAssertEqual(store.record(at: "/r/1")?.cloneReferenceCount, 750)
        XCTAssertEqual(store.totals(at: "/r")?.uniqueAllocatedSize, Int64(bytes / 750) * 750)
        try check(store)
    }

    func testReplacementInvalidatesOutstandingBuild() {
        let store = makeStore([row("/r/b/copy", 11, family: 10, refs: 3)])
        let (copy, changes) = store.beginCloneBuild()
        XCTAssertTrue(copy.buildCloneReferences { _ in nil })
        store.replaceAll([row("/r", 1), row("/r/alone", 11, family: 11)])
        XCTAssertFalse(store.installCloneBuild(from: copy, changes: changes))
        XCTAssertEqual(store.totals(at: "/r")?.uniqueAllocatedSize, 12_000)
    }

    func testCorrectedTotalsStayOutOfTheCheckpointAndReturnAfterReopening() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".shidx")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = makeStore([row("/r/b/copy", 11, family: 10, refs: 6)])
        let raw = store.totals(at: "/r")
        let snapshots = SnapshotStore()
        func repair(_ store: IndexStore) {
            let (copy, changes) = store.beginCloneBuild()
            XCTAssertTrue(copy.buildCloneReferences { path in
                store.indexedRecord(at: path)?.replacing(path: path, clones: 3, extendedFlags: 0)
            })
            XCTAssertTrue(store.installCloneBuild(from: copy, changes: changes))
            XCTAssertEqual(store.totals(at: "/r")?.uniqueAllocatedSize, 8000)
        }
        repair(store)
        try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: nil), to: url)
        XCTAssertNil(store.cloneReferences)
        let reopened = snapshots.store(from: try snapshots.load(from: url))
        XCTAssertEqual(reopened.totals(at: "/r"), raw)
        XCTAssertEqual(reopened.record(at: "/r/b/copy")?.cloneReferenceCount, 6)
        repair(reopened)
        XCTAssertEqual(reopened.overlayMutationCount, 0)
        try check(reopened)
    }

    func testMonitoringRefreshesSurvivingFamilyWithoutAnEventOnTheOriginal() throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let a = directory.appendingPathComponent("a"), b = directory.appendingPathComponent("b")
        try Data(repeating: 65, count: 524_288).write(to: a)
        let controller = IndexController(rootPath: directory.path, latency: 0.05)
        let history = SpaceActivity(root: directory.path)
        controller.observeActivity(history)
        try controller.start()
        defer { controller.stop() }
        func eventually(_ check: (IndexStore) -> Bool, line: UInt = #line) {
            let end = Date().addingTimeInterval(5)
            while Date() < end {
                if controller.withPresentationStore(check) { return }
                Thread.sleep(forTimeInterval: 0.02)
            }
            XCTFail("timed out waiting for the reference estimate", line: line)
        }
        eventually { $0.cloneReferences != nil }
        guard clonefile(a.path, b.path, 0) == 0, try DirectoryScanner().metadata(at: b.path)?.cloneReferenceCount == 2 else {
            throw XCTSkip("APFS clone metadata unavailable")
        }
        controller.process([FileSystemEvent(path: b.path, flags: 0, eventID: 0)])
        eventually { $0.record(at: a.path)?.cloneReferenceCount == 2 }
        XCTAssertEqual(unlink(b.path), 0)
        controller.process([FileSystemEvent(path: b.path, flags: 0, eventID: 0)])
        eventually { $0.record(at: a.path)?.cloneReferenceCount == 1 && $0.record(at: b.path) == nil }
        try check(controller.withStore { $0.copyForSnapshot(includingEstimates: true) }, at: directory.path)
        XCTAssertEqual(history.report(directory: directory.path, interval: 604_800).net, 0)
    }

    func testWritingOneHardLinkMovesItsAliasesOutOfTheOldCloneFamily() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let alias = root.appendingPathComponent("alias")
        let copy = root.appendingPathComponent("copy")
        let other = root.appendingPathComponent("other")
        try Data(repeating: 32, count: 1 << 20).write(to: source)
        let scanner = DirectoryScanner()
        let lookup: CloneReferences.Lookup = { try? scanner.metadata(at: $0) }
        guard clonefile(source.path, copy.path, 0) == 0, clonefile(source.path, other.path, 0) == 0,
              lookup(source.path)?.cloneReferenceCount == 3 else { throw XCTSkip("APFS clone metadata unavailable") }
        XCTAssertEqual(link(source.path, alias.path), 0)
        let initial = try scanner.scan(root: root.path).records
        let store = IndexStore(rootPath: root.path, records: initial)
        XCTAssertTrue(store.buildCloneReferences(lookup: lookup))
        let handle = try FileHandle(forWritingTo: source)
        try handle.write(contentsOf: Data(repeating: 71, count: 4096))
        try handle.close()
        let changed = try XCTUnwrap(lookup(source.path))
        XCTAssertTrue(store.apply(changed))

        func verify(_ index: IndexStore, line: UInt = #line) throws {
            let references = try XCTUnwrap(index.cloneReferences)
            let requests = references.requests(in: index, limit: 16)
            references.accept(requests.map { ($0, $0.read(lookup)) }, in: index)
            for path in [source.path, alias.path, copy.path, other.path] where FileManager.default.fileExists(atPath: path) {
                let current = try XCTUnwrap(lookup(path))
                let record = try XCTUnwrap(index.record(at: path))
                XCTAssertEqual(record.cloneID, current.cloneID, line: line)
                XCTAssertEqual(record.cloneReferenceCount, current.cloneReferenceCount, line: line)
            }
            let fresh = IndexStore(rootPath: root.path, records: try scanner.scan(root: root.path).records)
            XCTAssertEqual(index.totals(at: root.path), fresh.totals(at: root.path), line: line)
            try check(index, at: root.path, line: line)
        }
        try verify(store)
        let stale = initial.map { $0.path == source.path ? changed : $0 }
        let reopened = IndexStore(rootPath: root.path, records: stale)
        XCTAssertTrue(reopened.buildCloneReferences(lookup: lookup))
        try verify(reopened)
        XCTAssertTrue(store.remove(at: alias.path))
        XCTAssertEqual(unlink(alias.path), 0)
        try verify(store)
    }

    func testAPFSSurvivorAfterCopyOnWriteAndDeletion() throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let a = directory.appendingPathComponent("a"), b = directory.appendingPathComponent("b")
        let c = directory.appendingPathComponent("c")
        try Data(repeating: 81, count: 1 << 20).write(to: a)
        let scanner = DirectoryScanner()
        let store = IndexStore(rootPath: directory.path, records: try scanner.scan(root: directory.path).records)
        let lookup: CloneReferences.Lookup = { try? scanner.metadata(at: $0) }
        XCTAssertTrue(store.buildCloneReferences(lookup: lookup))
        let references = try XCTUnwrap(store.cloneReferences)
        guard clonefile(a.path, b.path, 0) == 0, lookup(b.path)?.cloneReferenceCount == 2 else {
            throw XCTSkip("APFS clone metadata unavailable")
        }
        XCTAssertTrue(store.insert(try XCTUnwrap(lookup(b.path))))
        XCTAssertEqual(store.record(at: a.path)?.cloneReferenceCount, 2)
        XCTAssertEqual(clonefile(b.path, c.path, 0), 0)
        XCTAssertTrue(store.insert(try XCTUnwrap(lookup(c.path))))
        XCTAssertEqual(store.record(at: a.path)?.cloneReferenceCount, 3)
        let handle = try FileHandle(forWritingTo: c)
        try handle.write(contentsOf: Data(repeating: 30, count: 4096))
        try handle.close()
        XCTAssertTrue(store.apply(try XCTUnwrap(lookup(c.path))))
        func refresh() {
            let batch = references.requests(in: store, limit: 32)
            references.accept(batch.map { ($0, $0.read(lookup)) }, in: store)
        }
        refresh()
        XCTAssertEqual(store.record(at: a.path)?.cloneReferenceCount, 2)
        XCTAssertEqual(unlink(b.path), 0)
        XCTAssertTrue(store.remove(at: b.path))
        refresh()
        for path in [a.path, c.path] {
            XCTAssertEqual(store.record(at: path)?.cloneReferenceCount, lookup(path)?.cloneReferenceCount)
        }
        let expected = try [a.path, c.path].map { try XCTUnwrap(lookup($0)) }.reduce(DirectoryTotals.zero) { $0 + .file($1) }
        XCTAssertEqual(store.totals(at: directory.path)?.uniqueAllocatedSize, expected.uniqueAllocatedSize)
        XCTAssertEqual(store.totals(at: directory.path)?.freeableSize, expected.freeableSize)
        try check(store, at: directory.path)
    }
}
