import Darwin
import XCTest
@testable import SpaceHelperCore

final class SharedAllocationTests: XCTestCase {
    private struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state ^ (state >> 29)
        }
    }

    private func row(_ path: String, inode: UInt64, bytes: UInt64? = nil, clone: UInt64? = nil, links: UInt32 = 1,
                     clones: UInt32 = 1, modified: Int64 = 0) -> FileMetadata {
        FileMetadata(path: path, identity: .init(deviceID: 1, fileID: inode), physicalDeviceID: 1,
                     kind: bytes == nil ? .directory : .file, logicalSize: bytes ?? 0, allocatedSize: bytes ?? 0,
                     dataAllocatedSize: bytes ?? 0, linkCount: links, cloneID: clone, cloneReferenceCount: clones,
                     flags: 0, extendedFlags: 0, modificationSeconds: modified, modificationNanoseconds: 0)
    }

    private func net(_ history: SpaceActivity, _ path: String = "/r", byPath: Bool = false) -> Int64 {
        history.report(directory: path, interval: 604_800, byPath: byPath).net
    }

    func testBlockSharingUsesCurrentRowsAndPreservesOriginalOrder() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("index.shidx")
        let snapshots = SnapshotStore()
        var files = [row("/r", inode: 1)]
        // Cross both 64-bit and 32-bit block boundaries, ending part way
        // through a block. Some unshared files have no clone ID at all.
        for i in 1...16_403 {
            let inode = UInt64(i + 100)
            files.append(row("/r/f\(i)", inode: inode, bytes: 4096,
                             clone: i % 3 == 0 ? nil : inode, modified: 1))
        }
        files[8_191] = row("/r/f8191", inode: 8_291, bytes: 512, clone: 108, clones: 2, modified: 1)
        files[8_192] = row("/r/f8192", inode: 8_292, bytes: 8192, clone: 108, clones: 2, modified: 1)
        files[8_193] = row("/r/f8193", inode: 8_293, bytes: 1024, clone: 109, clones: 1)
        files[16_383] = row("/r/f16383", inode: 44, bytes: 2048, links: 2, modified: 5)
        files[16_384] = row("/r/f16384", inode: 44, bytes: 4096, links: 2, modified: 4)
        files[16_385] = row("/r/f16385", inode: 16_485, bytes: 4096, clone: 110, clones: 2)
        let original = IndexStore(rootPath: "/r", records: files, lastEventID: 1)
        try snapshots.save(snapshots.makeSnapshot(from: original, fsEventsUUID: nil), to: url)
        let store = try snapshots.load(from: url).store
        func verify() throws {
            let expected = referenceAllocation(store)
            let actual = try XCTUnwrap(store.makeSharedAllocation())
            XCTAssertEqual(actual, expected)
            XCTAssertEqual(actual.bytes(of: .init(device: 1, id: 44)), 2048)
            var seen: [UInt32] = []
            XCTAssertTrue(store.forEachSharingFile(cancellation: nil) { id, identity, clone, links, clones in
                XCTAssertEqual(identity, store.identity(at: id))
                XCTAssertEqual(clone, store.value(.cloneIDs, id, as: UInt64.self))
                XCTAssertEqual(links, store.value(.linkCounts, id, as: UInt32.self))
                XCTAssertEqual(clones, store.value(.cloneReferenceCounts, id, as: UInt32.self))
                seen.append(id)
            })
            XCTAssertEqual(seen, (0..<UInt32(store.count)).filter { store.isLive($0) && store.sharedMember(of: $0)?.shares == true })
        }
        try verify()
        XCTAssertTrue(store.remove(at: "/r/f8191"))
        XCTAssertTrue(store.apply(row("/r/f16385", inode: 16_485, bytes: 512, clone: 16_485)))
        XCTAssertTrue(store.apply(row("/r/f1", inode: 101, bytes: 1536, clone: 112, clones: 2, modified: 7)))
        XCTAssertTrue(store.insert(row("/r/new", inode: 99_000, bytes: 4096, clone: 112, clones: 3)))
        try verify()
        let cancelled = ScanCancellation()
        cancelled.cancel()
        XCTAssertNil(store.makeSharedAllocation(cancellation: cancelled))
    }

    // Independent scalar reads, including a second pass for unmarked originals.
    private func referenceAllocation(_ store: IndexStore) -> SharedAllocation {
        var result = SharedAllocation()
        var newest: [SharedAllocation.Key: (Int64, Int64)] = [:]
        for explicit in [true, false] {
            for id in 0..<UInt32(store.count) where store.isLive(id) {
                guard let member = store.sharedMember(of: id), member.shares == explicit,
                      explicit || result.contains(member.key) else { continue }
                let modified = (store.value(.modificationSeconds, id, as: Int64.self),
                                store.value(.modificationNanoseconds, id, as: Int64.self))
                let newer = newest[member.key].map { modified > $0 } ?? true
                if newer { newest[member.key] = modified }
                result.load(member, isNewest: newer)
            }
        }
        return result
    }

    func testPreparedSharingRejectsNewCursorMutationOrCancelledWorker() {
        for action in ["advance", "change", "cancel", "install"] {
            let store = IndexStore(rootPath: "/r", records: [row("/r", inode: 1),
                row("/r/a", inode: 10, bytes: 4096), row("/r/b", inode: 11, bytes: 4096, clone: 10)], lastEventID: 1)
            let job = SharedAllocationPreparation(store: store, journal: "disk", queue: .global(), diagnostics: nil)
            switch action {
            case "advance": store.setLastEventID(2)
            case "change": XCTAssertTrue(store.remove(at: "/r/a"))
            case "cancel": job.cancel()
            default: break
            }
            job.wait()
            let history = SpaceActivity(root: "/r")
            store.activity = history
            XCTAssertEqual(store.installSharedAllocation(job), action == "install")
            XCTAssertFalse(store.installSharedAllocation(job))
            XCTAssertEqual(net(history), 0)
            XCTAssertTrue(store.remove(at: "/r/b"))
            XCTAssertEqual(net(history), action == "change" ? -4096 : 0)
            XCTAssertEqual(net(history, byPath: true), -4096)
        }
    }

    func testSpaceIsFreedWithTheLastCopy() {
        let store = IndexStore(rootPath: "/r", records: [row("/r", inode: 1), row("/r/original", inode: 10, bytes: 4096, clone: 10)])
        let history = SpaceActivity(root: "/r")
        store.activity = history
        XCTAssertTrue(store.insert(row("/r/copy", inode: 11, bytes: 4096, clone: 10, clones: 2)))
        XCTAssertEqual(net(history), 0)
        XCTAssertEqual(net(history, byPath: true), 4096)
        XCTAssertTrue(store.remove(at: "/r/original"))
        XCTAssertEqual(net(history), 0)
        XCTAssertEqual(net(history, "/r/original", byPath: true), -4096)
        XCTAssertTrue(store.remove(at: "/r/copy"))
        XCTAssertEqual(net(history), -4096)
        XCTAssertEqual(net(history, byPath: true), -4096)
        let report = history.report(directory: "/r", interval: 604_800)
        XCTAssertEqual(report.children, ["/r/copy": -4096])
        XCTAssertEqual(report.correction, 0)
        XCTAssertEqual(history.report(directory: "/r", interval: 604_800, byPath: true).children, ["/r/original": -4096])
    }

    func testRewrittenCopyCountsInFull() {
        let store = IndexStore(rootPath: "/r", records: [row("/r", inode: 1), row("/r/a", inode: 10, bytes: 4096, clone: 10),
                                                       row("/r/b", inode: 11, bytes: 4096, clone: 10, clones: 2)])
        let history = SpaceActivity(root: "/r")
        store.activity = history
        XCTAssertTrue(store.apply(row("/r/b", inode: 11, bytes: 4096, clone: 12)))
        XCTAssertEqual(net(history), 4096)
        XCTAssertEqual(net(history, byPath: true), 0)
        XCTAssertEqual(history.report(directory: "/r", interval: 604_800).children, ["/r/b": 4096])
    }

    func testChartsAndWindowsFollowTheMeasure() {
        let history = SpaceActivity(root: "/r")
        history.record(["/r/d/a": -8192, "/r/d/b": 4096], source: .live, duplicate: ["/r/d/a": -8192])
        for (byPath, expected) in [(false, Int64(4096)), (true, -4096)] {
            XCTAssertEqual(history.chartHistory(directory: "/r/d", byPath: byPath).points.last?.netBytes, expected)
            for interval in [60.0, 3600, 86_400, 604_800] {
                let now = Date()
                XCTAssertEqual(history.report(directory: "/r/d", interval: interval, now: now, byPath: byPath).trend?.points.last?.netBytes, expected)
                XCTAssertEqual(history.directoryWindow(directory: "/r/d", interval: interval, now: now, byPath: byPath).net, expected)
            }
        }
    }

    func testMeasuresSurviveSaving() throws {
        let store = IndexStore(rootPath: "/r", records: [row("/r", inode: 1), row("/r/d", inode: 2),
                                                       row("/r/d/a", inode: 10, bytes: 4096, clone: 10),
                                                       row("/r/d/b", inode: 11, bytes: 4096, clone: 10, clones: 2)])
        let history = SpaceActivity(root: "/r")
        store.activity = history
        XCTAssertTrue(store.remove(at: "/r/d/b"))
        let bucket = try XCTUnwrap(history.directoryBuckets(interval: 604_800, now: Date()).last)
        var cold = bucket
        cold.version.publish(try ActivitySegment(bucket: bucket))
        cold.adoptSegment()
        XCTAssertNotNil(cold.cold)
        XCTAssertEqual(cold.amount("/r/d"), 0)
        XCTAssertEqual(cold.byPath.amount("/r/d"), -4096)
        XCTAssertEqual(cold.byPath.amount("/r/d/b"), -4096)
        XCTAssertEqual(cold.correction("/r/d"), 0)
    }

    func testRealClonesFollowTheirEvents() throws {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func path(_ name: String) -> String { folder.appendingPathComponent(name).path }
        func write(_ name: String, seed: UInt8) throws {
            let file = open(path(name), O_CREAT | O_RDWR, 0o600)
            defer { close(file) }
            let data = Data((0..<(1 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31) ^ seed })
            XCTAssertEqual(data.withUnsafeBytes { Darwin.write(file, $0.baseAddress, $0.count) }, data.count)
            XCTAssertEqual(fsync(file), 0)
        }
        try write("a", seed: 1)
        let controller = IndexController(rootPath: folder.path, store: IndexStore(rootPath: folder.path,
            records: try DirectoryScanner().scan(root: folder.path).records))
        let history = SpaceActivity(root: folder.path)
        controller.observeActivity(history)
        defer { controller.stop() }
        var event: UInt64 = 1
        func process(_ names: String...) {
            controller.process(names.map { event += 1; return FileSystemEvent(path: path($0), flags: 0, eventID: event) })
        }
        func expect(_ disk: Int64, _ paths: Int64, line: UInt = #line) {
            XCTAssertEqual(net(history, folder.path), disk << 20, line: line)
            XCTAssertEqual(net(history, folder.path, byPath: true), paths << 20, line: line)
        }
        guard clonefile(path("a"), path("b"), 0) == 0 else { throw XCTSkip("clonefile unavailable on test volume") }
        process("b")
        expect(0, 1)
        XCTAssertEqual(link(path("a"), path("c")), 0)
        process("c")
        expect(0, 2)
        try write("b", seed: 2)
        process("b")
        expect(1, 2)
        XCTAssertEqual(unlink(path("a")), 0)
        process("a")
        expect(1, 1)
        XCTAssertEqual(unlink(path("c")), 0)
        process("c")
        expect(0, 0)
        XCTAssertEqual(unlink(path("b")), 0)
        process("b")
        expect(-1, -1)
        // Every link changes with the file, but only one gets the event.
        try write("d", seed: 3)
        XCTAssertEqual(link(path("d"), path("e")), 0)
        process("d", "e")
        expect(0, 1)
        XCTAssertEqual(truncate(path("e"), 0), 0)
        process("e")
        expect(-1, 0)
        try write("e", seed: 4)
        process("e")
        expect(0, 1)
        XCTAssertEqual(unlink(path("d")), 0)
        process("d")
        expect(0, 0)
        XCTAssertEqual(unlink(path("e")), 0)
        process("e")
        expect(-1, -1)
    }

    /// The history has changes which the index has not saved. After a restart
    /// they arrive again, in any number of parts or not at all.
    func testRestartDoesNotRepeatSharedChanges() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000), size: Int64 = 1_580_000_000
        for (copies, change) in [(4, -size), (4, size), (100, -size)] {
            let base = UUID()
            let history = SpaceActivity(root: "/r", now: start)
            let changes = Dictionary(uniqueKeysWithValues: (0..<copies).map { ("/r/d\($0 / 2)/clone\($0)", change) })
            history.markIndexFreeze(savedAt: start, eventID: 1, records: 9, allocated: 100, checkpointID: base)
            history.commitIndexFreeze(base, base: true)
            history.record(changes, source: .live, now: start + 1, possiblyShared: changes, duplicate: changes)
            history.record(["/r/d0/own": 4096], source: .live, now: start + 1)
            let total = change * Int64(copies) + 4096
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: folder) }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent("history.json")
            try ChangeHistoryStore.Writer().save(history.archive(scope: ["disk"], eventID: 2, records: 9, allocated: 100 + total,
                                                                 now: start + 2), to: url, periodic: false)
            let paths = changes.keys.sorted()
            // The last part stands for what happened to be undone meanwhile.
            for parts in [[copies], [copies / 2, copies / 2], Array(repeating: 1, count: copies), [copies / 2], []] {
                let archive = try XCTUnwrap(ChangeHistoryStore.load(from: url)?.activity)
                let resumed = SpaceActivity(root: "/r", now: start + 10)
                XCTAssertEqual(resumed.restore(archive, scope: ["disk"], eventID: 1, records: 9, allocated: 100,
                                               indexSavedAt: start, checkpointID: base), .anchored)
                var next = 0
                for count in parts {
                    var part = Dictionary(uniqueKeysWithValues: paths[next..<(next + count)].map { ($0, change) })
                    let duplicate = part
                    if next == 0 { part["/r/d0/own"] = 4096 }
                    resumed.record(part, source: .replay, now: start + 11, possiblyShared: duplicate, duplicate: duplicate)
                    next += count
                }
                resumed.caughtUp(now: start + 12)
                let own: Int64 = parts.isEmpty ? 0 : 4096
                let disk = resumed.report(directory: "/r", interval: 3600, now: start + 13)
                XCTAssertEqual(disk.net, own, "\(copies) \(parts)")
                XCTAssertEqual(disk.possiblySharedAllocationDelta, disk.duplicateAllocationDelta)
                XCTAssertEqual(resumed.report(directory: "/r", interval: 3600, now: start + 13, byPath: true).net,
                               change * Int64(next) + own, "\(copies) \(parts)")
            }
        }
    }

    /// Counting by path also restores how much of a change came from a replay.
    func testReplayedClonesStayCorrections() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let history = SpaceActivity(root: "/r", now: start)
        history.record(["/r/d/clone": -8192], source: .replay, now: start + 100, duplicate: ["/r/d/clone": -8192])
        for byPath in [false, true] {
            let report = history.report(directory: "/r/d", interval: 60, now: start + 101, byPath: byPath)
            XCTAssertEqual(report.directoryRate, 0)
            XCTAssertEqual(report.net, byPath ? -8192 : 0)
            XCTAssertEqual(report.correction, report.net)
            XCTAssertEqual(report.sources["replay"], report.net)
            XCTAssertEqual(Set(report.sources.keys), ["replay", "duplicateAllocation"])
        }
        // When the clone disappeared is unknown, so the earlier size is too.
        let past = try history.timelineRead(now: start + 200).directoryQuery(directory: "/r", at: start + 60, through: nil,
            sizes: ["/r": 50_000, "/r/d": 50_000], issues: [])
        XCTAssertNil(past.page.children.first { $0.path == "/r/d" }?.estimatedBytes)
    }

    func testFoldingKeepsTheLargestClones() throws {
        let history = SpaceActivity(root: "/r")
        var changes = Dictionary(uniqueKeysWithValues: (0..<6000).map { ("/r/d/f\($0)", Int64(4096)) })
        changes["/r/d/clone"] = 200_000_000
        history.record(changes, source: .live, duplicate: ["/r/d/clone": 200_000_000])
        let bucket = try XCTUnwrap(history.directoryBuckets(interval: 604_800, now: Date(), byPath: true).last)
        XCTAssertLessThan(bucket.expanded().paths.count, 2_000)
        XCTAssertEqual(bucket.amount("/r/d/clone"), 200_000_000)
    }

    /// Random changes to clones and hard links. Only the path that changes is
    /// read again, so the others keep the counts they were indexed with.
    func testRandomChangesMatchTheDisk() {
        for seed in 1...60 {
            var random = Seeded(state: UInt64(seed))
            struct File { var inode: UInt64; var blocks: UInt64 }
            var files: [String: File] = [:], sizes: [UInt64: UInt64] = [:], nextID: UInt64 = 100
            var modified: [UInt64: Int64] = [:], known: [String: UInt64] = [:]
            var folders = ["/r/x", "/r/y", "/r/z"]
            func disk() -> Int64 { Set(files.values.map(\.blocks)).reduce(0) { $0 + Int64(sizes[$1]!) } }
            // The index has the size of a path from when it was last read.
            func paths() -> Int64 { files.keys.reduce(0) { $0 + Int64(known[$1]!) } }
            func read(_ path: String) -> FileMetadata {
                let file = files[path]!
                known[path] = sizes[file.blocks]!
                return row(path, inode: file.inode, bytes: sizes[file.blocks]!, clone: file.blocks,
                           links: UInt32(files.values.filter { $0.inode == file.inode }.count),
                           clones: UInt32(Set(files.values.filter { $0.blocks == file.blocks }.map(\.inode)).count),
                           modified: modified[file.inode] ?? 0)
            }
            func create(_ path: String) {
                nextID += 1
                files[path] = File(inode: nextID, blocks: nextID)
                sizes[nextID] = UInt64.random(in: 0...3, using: &random) * 4096
            }
            func copy(_ path: String, from source: String, link: Bool) {
                nextID += 1
                files[path] = File(inode: link ? files[source]!.inode : nextID, blocks: files[source]!.blocks)
                modified[files[path]!.inode] = modified[files[source]!.inode]
            }
            var used = 0
            func newPath() -> String { used += 1; return folders.randomElement(using: &random)! + "/f\(used)" }
            for _ in 0..<12 {
                let path = newPath()
                if let source = files.keys.sorted().randomElement(using: &random), Bool.random(using: &random) {
                    copy(path, from: source, link: Bool.random(using: &random))
                } else { create(path) }
            }
            // Scanned before the last copies appeared, the originals show no sharing.
            let records = [row("/r", inode: 1)] + folders.enumerated().map { row($1, inode: UInt64($0 + 2)) }
                + files.keys.sorted().map(read)
            var store = IndexStore(rootPath: "/r", records: records)
            let history = SpaceActivity(root: "/r")
            store.activity = history
            let diskBefore = disk(), pathsBefore = paths()
            for step in 1...60 {
                let present = files.keys.sorted()
                switch Int.random(in: 0..<12, using: &random) {
                case 0, 1:
                    let path = newPath()
                    create(path)
                    XCTAssertTrue(store.insert(read(path)))
                case 2, 3, 4:
                    guard let source = present.randomElement(using: &random) else { continue }
                    let path = newPath()
                    copy(path, from: source, link: Bool.random(using: &random))
                    XCTAssertTrue(store.insert(read(path)))
                case 5:
                    // Rewriting gives every link of the file blocks of its own.
                    guard let path = present.randomElement(using: &random) else { continue }
                    let inode = files[path]!.inode
                    modified[inode] = Int64(step)
                    nextID += 1
                    sizes[nextID] = UInt64.random(in: 0...3, using: &random) * 4096
                    let links = present.filter { files[$0]!.inode == inode }
                    for link in links { files[link]!.blocks = nextID }
                    for link in links { XCTAssertTrue(store.apply(read(link))) }
                case 6, 7:
                    guard let path = present.randomElement(using: &random) else { continue }
                    files[path] = nil
                    XCTAssertTrue(store.remove(at: path))
                case 8:
                    guard let path = present.randomElement(using: &random) else { continue }
                    let target = newPath()
                    files[target] = files.removeValue(forKey: path)
                    XCTAssertTrue(store.move(from: path, to: target, metadata: read(target)))
                case 9:
                    // A file that no other one shares keeps its blocks' ID, and
                    // only one of its links gets an event.
                    guard let path = present.randomElement(using: &random) else { continue }
                    let file = files[path]!
                    guard files.values.allSatisfy({ $0.blocks != file.blocks || $0.inode == file.inode }) else { continue }
                    modified[file.inode] = Int64(step)
                    sizes[file.blocks] = UInt64.random(in: 0...3, using: &random) * 4096
                    XCTAssertTrue(store.apply(read(path)))
                case 10:
                    // A restart counts again from what the index has. It can't
                    // know a size that no remaining path was read with.
                    let current = Set(present.filter {
                        store.record(at: $0)!.modificationSeconds == modified[files[$0]!.inode] ?? 0
                    }.map { files[$0]!.blocks })
                    guard current == Set(files.values.map(\.blocks)) else { continue }
                    store.activity = nil
                    store = IndexStore(rootPath: "/r", records: store.records.values.sorted { $0.path < $1.path })
                    store.activity = history
                default:
                    let index = Int.random(in: 0..<folders.count, using: &random), old = folders[index]
                    used += 1
                    let new = "/r/moved\(used)"
                    let inode = store.record(at: old)!.identity.fileID
                    if Bool.random(using: &random) {
                        for path in present where path.hasPrefix(old + "/") {
                            files[new + path.dropFirst(old.count)] = files.removeValue(forKey: path)
                            known[new + path.dropFirst(old.count)] = known[path]
                        }
                        XCTAssertTrue(store.move(from: old, to: new, metadata: row(new, inode: inode)))
                    } else {
                        for path in present where path.hasPrefix(old + "/") { files[path] = nil }
                        XCTAssertTrue(store.remove(at: old))
                        nextID += 1
                        XCTAssertTrue(store.insert(row(new, inode: nextID)))
                    }
                    folders[index] = new
                }
                XCTAssertEqual(net(history), disk() - diskBefore, "seed \(seed) step \(step)")
                XCTAssertEqual(net(history, byPath: true), paths() - pathsBefore, "seed \(seed) step \(step)")
                if net(history) != disk() - diskBefore { return }
            }
        }
    }

    func testMappedBranchMoveAndRemovalKeepOutsideLinksAndUpdatedCloneKeys() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("tree.shidx")
        let snapshots = SnapshotStore()
        var files = [row("/r", inode: 1), row("/r/tree", inode: 2), row("/r/tree/nested", inode: 3),
                     row("/r/kept", inode: 4, bytes: 4096, clone: 4, clones: 2),
                     row("/r/link", inode: 5, bytes: 4096, links: 2),
                     row("/r/tree/alias", inode: 5, bytes: 4096, links: 2)]
        for i in 0..<17_000 {
            let parent = i.isMultiple(of: 2) ? "/r/tree" : "/r/tree/nested"
            files.append(row(parent + "/f\(i)", inode: UInt64(100 + i), bytes: 4096))
        }
        let original = IndexStore(rootPath: "/r", records: files, lastEventID: 1)
        try snapshots.save(snapshots.makeSnapshot(from: original, fsEventsUUID: nil), to: url)
        let store = try snapshots.load(from: url).store
        // One replacement shares outside the branch. An appended clone
        // shares with an unmarked original in the last mapped block.
        XCTAssertTrue(store.apply(row("/r/tree/f0", inode: 100, bytes: 4096, clone: 4, clones: 2)))
        XCTAssertTrue(store.insert(row("/r/tree/new", inode: 40_000, bytes: 4096, clone: 17_099, clones: 2)))
        XCTAssertTrue(store.buildCloneReferences(lookup: { _ in nil }))
        let history = SpaceActivity(root: "/r")
        store.activity = history
        let paths: Int64 = 17_002 * 4096
        let unique: Int64 = 16_999 * 4096
        XCTAssertTrue(store.move(from: "/r/tree", to: "/r/moved", metadata: row("/r/moved", inode: 2)))
        XCTAssertEqual(net(history), 0)
        XCTAssertEqual(net(history, "/r/moved"), unique)
        XCTAssertEqual(net(history, "/r/moved", byPath: true), paths)
        XCTAssertTrue(store.remove(at: "/r/moved"))
        XCTAssertEqual(net(history), -unique)
        XCTAssertEqual(net(history, byPath: true), -paths)
        XCTAssertEqual(net(history, "/r/moved"), 0)
        XCTAssertEqual(store.recordCount, 3)
        XCTAssertTrue(store.remove(at: "/r/kept"))
        XCTAssertTrue(store.remove(at: "/r/link"))
        XCTAssertEqual(net(history), -unique - 8192)
    }

    func testLargeFoldersMoveAndDisappearTogether() {
        for partner in ["/r/other", "/r/d/deep"] {
            var records = [row("/r", inode: 1), row("/r/d", inode: 2), row("/r/d/deep", inode: 3), row("/r/other", inode: 4)]
            for index in 0..<300 {
                let inode = UInt64(index * 2 + 10)
                records.append(row("/r/d/a\(index)", inode: inode, bytes: 4096, clone: inode))
                records.append(row(partner + "/b\(index)", inode: inode + 1, bytes: 4096, clone: inode, clones: 2))
            }
            let store = IndexStore(rootPath: "/r", records: records)
            let history = SpaceActivity(root: "/r")
            store.activity = history
            let inside = partner.hasPrefix("/r/d")
            XCTAssertTrue(store.move(from: "/r/d", to: "/r/e", metadata: row("/r/e", inode: 2)))
            XCTAssertEqual(net(history), 0)
            XCTAssertEqual(net(history, "/r/e"), inside ? 300 * 4096 : 0)
            XCTAssertEqual(net(history, "/r/e", byPath: true), (inside ? 600 : 300) * 4096)
            XCTAssertTrue(store.remove(at: "/r/e"))
            XCTAssertEqual(net(history), inside ? -300 * 4096 : 0)
            XCTAssertEqual(net(history, byPath: true), (inside ? -600 : -300) * 4096)
            XCTAssertTrue(store.remove(at: "/r/other"))
            XCTAssertEqual(net(history), -300 * 4096)
        }
    }
}
