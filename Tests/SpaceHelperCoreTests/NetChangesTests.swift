import Foundation
import XCTest
@testable import SpaceHelperCore

final class NetChangesTests: XCTestCase {
    private let snapshots = SnapshotStore()
    private var directory: URL!
    private var root: String { directory.appendingPathComponent("root").path }
    private var url: URL { directory.appendingPathComponent("index.shidx") }
    private var volume: String? { FSEventsWatcher.volumeUUID(for: root) }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func item(_ name: String, id: UInt64, bytes: UInt64 = 1, directory: Bool = false,
                      links: UInt32 = 1) -> FileMetadata {
        FileMetadata(path: name.isEmpty ? root : root + "/" + name, identity: FileIdentity(deviceID: -7, fileID: id),
                     physicalDeviceID: 1, kind: directory ? .directory : .file, logicalSize: bytes, allocatedSize: bytes,
                     dataAllocatedSize: bytes, linkCount: links, cloneID: nil, cloneReferenceCount: 0,
                     flags: 0, extendedFlags: 0, modificationSeconds: 1, modificationNanoseconds: 0)
    }

    private static let folders: [String] = {
        var paths = [""], level = [""]
        for _ in 0..<3 {
            level = level.flatMap { parent in ["a", "b", "é"].map { parent + "/" + $0 } }
            paths += level
        }
        return paths
    }()

    /// Enough files for a delta, and a small tree the tests change.
    private func makeStore() throws -> IndexStore {
        if !FileManager.default.fileExists(atPath: url.path) {
            let tree = [item("a", id: 11, directory: true), item("a/b", id: 12, directory: true),
                        item("a/f", id: 13), item("a/b/f", id: 14), item("a/b/g", id: 15), item("g", id: 16)]
            let files = (0..<11_000).map { item("file-\($0)", id: UInt64(1_000 + $0)) }
            let store = IndexStore(rootPath: root, records: [item("", id: 1, directory: true)] + tree + files, lastEventID: 1)
            try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: volume), to: url)
        }
        try? FileManager.default.removeItem(at: SnapshotStore.deltaURL(for: url))
        return try reopen()
    }

    private func reopen() throws -> IndexStore {
        try snapshots.store(from: snapshots.load(from: url, expectedRoot: root))
    }

    /// Writes the checkpoint, checks what a restart reads and returns its
    /// changes, or nil when the log is full.
    private func write(_ store: IndexStore, _ message: String = "",
                       line: UInt = #line) throws -> [IndexStore.SaveChanges.Mutation]? {
        store.setLastEventID(store.lastEventID + 1)
        let pending = try XCTUnwrap(store.freezeCheckpointDelta(volumeUUID: volume), message, line: line)
        guard try pending.write(beside: url) else { return nil }
        let restored = try reopen()
        XCTAssertEqual(restored.lastEventID, store.lastEventID, message, line: line)
        XCTAssertTrue(restored.hasSameContent(as: store), message, line: line)
        for name in Self.folders {
            XCTAssertEqual(restored.totals(at: root + name), store.totals(at: root + name), message, line: line)
        }
        return pending.delta.mutations
    }

    @discardableResult
    private func checkpoint(_ store: IndexStore, line: UInt = #line) throws -> [IndexStore.SaveChanges.Mutation] {
        try XCTUnwrap(write(store, line: line), line: line)
    }

    private func buildTree(_ store: IndexStore, _ name: String, files: Int, id: UInt64) {
        XCTAssertTrue(store.apply(item(name, id: id, directory: true)))
        for folder in 0..<10 {
            let path = "\(name)/\(folder)"
            XCTAssertTrue(store.apply(item(path, id: id + UInt64(folder) + 1, directory: true)))
            for file in 0..<files / 10 {
                XCTAssertTrue(store.apply(item("\(path)/\(file)", id: id + 100 + UInt64(folder * files + file))))
            }
            XCTAssertTrue(store.apply(item(path, id: id + UInt64(folder) + 1, bytes: 9, directory: true)))
        }
    }

    func testDeletedTreesLeaveNothingAndDoNotForceFullSaves() throws {
        let store = try makeStore()
        // Three times the limit of a small index.
        for round in 0..<25 {
            buildTree(store, "build", files: 1_000, id: UInt64(1_000_000 * (round + 1)))
            XCTAssertTrue(store.remove(at: root + "/build"))
        }
        XCTAssertTrue(store.apply(item("kept", id: 50)))
        XCTAssertEqual(try checkpoint(store).count, 1)
    }

    func testDeletingAnExistingTreeDropsEarlierChangesBelowIt() throws {
        let store = try makeStore()
        XCTAssertTrue(store.apply(item("a/new", id: 60)))
        XCTAssertTrue(store.apply(item("a/f", id: 13, bytes: 7)))
        XCTAssertTrue(store.remove(at: root + "/a/b/f"))
        XCTAssertTrue(store.remove(at: root + "/a"))
        let changes = try checkpoint(store)
        XCTAssertEqual(changes.count, 1)
        guard case .remove(root + "/a") = changes[0] else { return XCTFail() }
    }

    func testFilesWrittenUnderATemporaryNameKeepOnlyTheirResult() throws {
        let store = try makeStore()
        // As in an atomic replacement whose temporary folder goes away.
        XCTAssertTrue(store.apply(item("tmp", id: 70, directory: true)))
        XCTAssertTrue(store.apply(item("tmp/x", id: 71)))
        XCTAssertTrue(store.apply(item("tmp/x", id: 71, bytes: 5)))
        XCTAssertTrue(store.remove(at: root + "/g"))
        XCTAssertTrue(store.apply(item("g", id: 71, bytes: 5)))
        XCTAssertTrue(store.remove(at: root + "/tmp"))
        XCTAssertTrue(store.apply(item("g", id: 71, bytes: 6)))
        XCTAssertEqual(try checkpoint(store).count, 2)
        XCTAssertEqual(try reopen().record(at: root + "/g"), item("g", id: 71, bytes: 6))
    }

    func testRenamedFileKeepsItsPlaceWhenTheOldNameIsReused() throws {
        let store = try makeStore()
        // As in log rotation.
        for step in 0..<3 {
            _ = store.remove(at: root + "/g.2")
            if let old = store.record(at: root + "/g.1") {
                XCTAssertTrue(store.move(from: old.path, to: root + "/g.2", metadata: old))
            }
            let current = try XCTUnwrap(store.record(at: root + "/g"))
            XCTAssertTrue(store.move(from: current.path, to: root + "/g.1", metadata: current))
            XCTAssertTrue(store.insert(item("g", id: UInt64(80 + step))))
        }
        try checkpoint(store)
    }

    func testExistingFileThatPassesThroughADeletedFolder() throws {
        let store = try makeStore()
        XCTAssertTrue(store.apply(item("tmp", id: 90, directory: true)))
        XCTAssertTrue(store.move(from: root + "/g", to: root + "/tmp/g", metadata: item("tmp/g", id: 16)))
        XCTAssertTrue(store.move(from: root + "/tmp/g", to: root + "/h", metadata: item("h", id: 16)))
        XCTAssertTrue(store.remove(at: root + "/tmp"))
        try checkpoint(store)
        XCTAssertNotNil(try reopen().record(at: root + "/h"))
    }

    func testRenamedFolderKeepsTheChangesMadeUnderItsOldName() throws {
        let store = try makeStore()
        buildTree(store, "staging", files: 20, id: 1_000_000)
        let folder = item("installed", id: 1_000_000, directory: true)
        XCTAssertTrue(store.move(from: root + "/staging", to: folder.path, metadata: folder))
        XCTAssertTrue(store.remove(at: root + "/installed/0"))
        try checkpoint(store)
        XCTAssertNotNil(try reopen().record(at: root + "/installed/1/0"))
        // Moved to the trash and deleted, as a whole.
        XCTAssertTrue(store.move(from: folder.path, to: root + "/a/trash", metadata: folder))
        XCTAssertTrue(store.remove(at: root + "/a/trash"))
        let changes = try checkpoint(store)
        XCTAssertEqual(changes.count, 1)
        guard case .remove(folder.path) = changes[0] else { return XCTFail() }
    }

    func testPathDeletedInTwoFoldersThatHadTheSameName() throws {
        let store = try makeStore()
        XCTAssertTrue(store.apply(item("t", id: 120, directory: true)))
        XCTAssertTrue(store.apply(item("t/f", id: 121)))
        XCTAssertTrue(store.move(from: root + "/t", to: root + "/old", metadata: item("old", id: 120, directory: true)))
        XCTAssertTrue(store.remove(at: root + "/old"))
        XCTAssertTrue(store.move(from: root + "/a/b", to: root + "/t", metadata: item("t", id: 12, directory: true)))
        XCTAssertTrue(store.remove(at: root + "/t/f"))
        XCTAssertEqual(try checkpoint(store).count, 2)
    }

    func testFileRescuedFromARenamedFolderThatIsDeleted() throws {
        let store = try makeStore()
        XCTAssertTrue(store.move(from: root + "/a", to: root + "/old", metadata: item("old", id: 11, directory: true)))
        XCTAssertTrue(store.move(from: root + "/old/f", to: root + "/f", metadata: item("f", id: 13)))
        XCTAssertTrue(store.remove(at: root + "/old"))
        try checkpoint(store)
        XCTAssertNotNil(try reopen().record(at: root + "/f"))
    }

    func testNamesFollowTheIndexInIgnoringUnicodeSpelling() throws {
        let store = try makeStore()
        XCTAssertTrue(store.apply(item("m\u{E9}", id: 100)))
        XCTAssertTrue(store.apply(item("me\u{301}", id: 101)))
        XCTAssertTrue(store.remove(at: root + "/m\u{E9}"))
        XCTAssertTrue(store.apply(item("n\u{E9}", id: 102, directory: true)))
        XCTAssertTrue(store.apply(item("ne\u{301}/x", id: 103)))
        XCTAssertTrue(store.remove(at: root + "/n\u{E9}"))
        XCTAssertEqual(try checkpoint(store).count, 0)
    }

    func testReplacedFileIsStillFoundByItsNewIdentityAfterARename() throws {
        let store = try makeStore()
        XCTAssertTrue(store.move(from: root + "/g", to: root + "/h", metadata: item("h", id: 16)))
        XCTAssertTrue(store.apply(item("h", id: 110)))
        XCTAssertTrue(store.apply(item("a/f", id: 111)))
        XCTAssertTrue(store.move(from: root + "/a/f", to: root + "/i", metadata: item("i", id: 111)))
        try checkpoint(store)
        let restored = try reopen()
        XCTAssertTrue(restored.apply(item("h2", id: 110)))
        XCTAssertTrue(restored.apply(item("i2", id: 111)))
        XCTAssertNil(restored.record(at: root + "/h"))
        XCTAssertNil(restored.record(at: root + "/i"))
    }

    func testFileThatReusesTheIDOfAFolderDoesNotReplaceIt() throws {
        let store = try makeStore()
        XCTAssertTrue(store.apply(item("reused", id: 11)))
        XCTAssertEqual(store.record(at: root + "/a")?.kind, .directory)
        XCTAssertNotNil(store.record(at: root + "/a/b/f"))
        try checkpoint(store)
    }

    func testUnwrittenCheckpointIsReducedWithLaterChanges() throws {
        let store = try makeStore()
        buildTree(store, "build", files: 100, id: 1_000_000)
        XCTAssertNotNil(store.freezeCheckpointDelta(volumeUUID: volume))
        XCTAssertTrue(store.remove(at: root + "/build"))
        XCTAssertTrue(store.apply(item("kept", id: 50)))
        XCTAssertEqual(try checkpoint(store).count, 1)
    }

    func testRandomHistoriesRestoreTheSameIndex() throws {
        struct Generator: RandomNumberGenerator {
            var state: UInt64
            mutating func next() -> UInt64 {
                state &+= 0x9E37_79B9_7F4A_7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
                z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                return z ^ (z >> 31)
            }
        }
        let rounds = Int(ProcessInfo.processInfo.environment["NET_CHANGES_ROUNDS"] ?? "") ?? 12
        let first = UInt64(ProcessInfo.processInfo.environment["NET_CHANGES_SEED"] ?? "") ?? 1
        var written = 0, reloads = 0
        seeds: for seed in first..<first + UInt64(rounds) {
            var random = Generator(state: seed)
            var nextID: UInt64 = 1_000_000
            let store = try makeStore()
            /// Existing paths of the small tree, optionally only its folders.
            func existing(folders: Bool = false) -> [String] {
                let paths = Self.folders.dropFirst() + (folders ? [] : Self.folders.dropLast(27).flatMap { parent in
                    ["f", "g", "h"].map { parent + "/" + $0 }
                })
                return paths.map { String($0.dropFirst()) }.filter {
                    guard let record = store.record(at: root + "/" + $0) else { return false }
                    return !folders || record.kind == .directory
                }
            }
            func newPath(_ names: [String]) -> String {
                let parents = [""] + existing(folders: true).filter { $0.count < 5 }.map { $0 + "/" }
                let path = parents.randomElement(using: &random)! + names.randomElement(using: &random)!
                return Bool.random(using: &random) ? path : path.decomposedStringWithCanonicalMapping
            }
            // Loads the log again after some checkpoints and lets it take the
            // place of the live index a few changes later.
            var reloaded: (store: IndexStore, changes: IndexStore.SaveChanges)?
            func installReload() {
                guard let (prepared, changes) = reloaded else { return }
                reloaded = nil
                let before = store.copyForSnapshot()
                XCTAssertTrue(store.installSavedBase(prepared, changes: changes), "seed \(seed)")
                XCTAssertTrue(store.hasSameContent(as: before), "seed \(seed)")
                for name in Self.folders {
                    XCTAssertEqual(store.totals(at: root + name), before.totals(at: root + name), "seed \(seed)")
                }
                reloads += 1
            }
            for _ in 0..<Int.random(in: 10...250, using: &random) {
                nextID += 1
                if Int.random(in: 0..<12, using: &random) == 0 { installReload() }
                let bytes = UInt64.random(in: 1...9, using: &random)
                switch Int.random(in: 0..<100, using: &random) {
                case 0..<20:
                    let name = newPath(["a", "b", "é"])
                    let old = store.record(at: root + "/" + name)
                    let id = old?.kind == .directory && bytes > 1 ? old!.identity.fileID : nextID
                    XCTAssertTrue(store.apply(item(name, id: id, bytes: bytes, directory: true)))
                case 20..<48:
                    let name = newPath(["a", "f", "g", "h"])
                    if bytes == 9, let other = existing().randomElement(using: &random) {
                        // A rename, or a file ID used again after a folder.
                        let id = store.record(at: root + "/" + other)!.identity.fileID
                        XCTAssertTrue(store.apply(item(name, id: id, bytes: bytes)))
                        continue
                    }
                    let old = store.record(at: root + "/" + name)
                    let id = old?.kind == .file && bytes > 3 ? old!.identity.fileID : nextID
                    XCTAssertTrue(store.apply(item(name, id: id, bytes: bytes)))
                case 48..<54:
                    guard let other = existing().randomElement(using: &random),
                          let source = store.record(at: root + "/" + other), source.kind == .file else { continue }
                    let name = newPath(["f", "g", "h"])
                    XCTAssertTrue(store.apply(item(other, id: source.identity.fileID, bytes: bytes, links: 2)))
                    XCTAssertTrue(store.apply(item(name, id: source.identity.fileID, bytes: bytes, links: 2)))
                case 54..<69:
                    if let name = existing().randomElement(using: &random) { XCTAssertTrue(store.remove(at: root + "/" + name)) }
                case 69..<97:
                    guard let other = existing().randomElement(using: &random),
                          let source = store.record(at: root + "/" + other) else { continue }
                    let from = source.path, name = newPath(source.kind == .directory ? ["a", "b", "é"] : ["f", "g", "h"])
                    let to = root + "/" + name
                    guard !PathRules.contains(to, under: from), !PathRules.contains(from, under: to) else { continue }
                    _ = store.remove(at: to)
                    XCTAssertTrue(store.move(from: from, to: to, metadata: item(
                        name, id: source.identity.fileID, bytes: bytes, directory: source.kind == .directory, links: source.linkCount)))
                case 97:
                    // A checkpoint that is never written.
                    installReload()
                    _ = store.freezeCheckpointDelta(volumeUUID: volume)
                default:
                    installReload()
                    guard try write(store, "seed \(seed)") != nil else { continue seeds }
                    written += 1
                    guard Bool.random(using: &random) else { continue }
                    let last = try XCTUnwrap(SnapshotDeltaLog.read(beside: url)).last
                    let changes = store.beginSaveChanges(coalesceUpdates: true)
                    reloaded = (try XCTUnwrap(IndexStore.reload(last, onto: XCTUnwrap(store.base), beside: url)), changes)
                }
            }
            installReload()
            if try write(store, "seed \(seed)") != nil { written += 1 }
            if testRun?.failureCount ?? 0 > 0 { return }
        }
        XCTAssertGreaterThan(written, rounds)
        XCTAssertGreaterThan(reloads, 0)
    }
}
