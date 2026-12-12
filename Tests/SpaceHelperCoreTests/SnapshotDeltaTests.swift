import CryptoKit
import XCTest
@testable import SpaceHelperCore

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

    private func record(_ name: String, fileID: UInt64 = 1, bytes: UInt64 = 1, directory: Bool = false) -> FileMetadata {
        FileMetadata(path: name.isEmpty ? root : root + "/" + name, name: name,
                     identity: FileIdentity(deviceID: -7, fileID: fileID), physicalDeviceID: 1,
                     kind: directory ? .directory : .file, logicalSize: bytes, allocatedSize: bytes,
                     dataAllocatedSize: bytes, linkCount: 1, cloneID: nil, cloneReferenceCount: 0,
                     flags: 0, extendedFlags: 0, modificationSeconds: 1, modificationNanoseconds: 0)
    }

    private func makeBase() throws -> IndexStore {
        let items = (1...11000).map { record("file-\($0)", fileID: UInt64($0 + 10)) }
        let store = IndexStore(rootPath: root, records: [record("", directory: true)] + items, lastEventID: 45)
        try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: volume), to: url)
        XCTAssertLessThan(store.mappedByteCount, SnapshotDelta.minimumBaseBytes)
        return store
    }

    private func reopen() throws -> IndexStore {
        try snapshots.store(from: snapshots.load(from: url, expectedRoot: root))
    }

    private func controller(_ store: IndexStore, interval: TimeInterval = 3600) -> IndexController {
        let controller = IndexController(rootPath: root, store: store, savedFSEventsUUID: volume)
        controller.configurePersistence(at: url, options: PersistenceOptions(interval: interval))
        return controller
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
        XCTAssertTrue(try invalidReplay.write(beside: url))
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
        XCTAssertTrue(try XCTUnwrap(store.checkpointDelta(volumeUUID: volume)).write(beside: url))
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
        XCTAssertEqual(try SnapshotDelta.read(beside: url)?.mutations.count, 6)
        let restored = try reopen()
        XCTAssertNil(restored.record(at: interim.path))
        XCTAssertEqual(restored.records, store.records)
        XCTAssertEqual(restored.totals, store.totals)
        XCTAssertEqual(restored.lastEventID, 120)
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
        let delta = try XCTUnwrap(SnapshotDelta.read(beside: url))
        XCTAssertEqual(delta.mutations.count, 6)
        let restored = try reopen()
        XCTAssertEqual(restored.records, store.records)
        XCTAssertEqual(restored.totals, store.totals)
        XCTAssertEqual(restored.lastEventID, 110)
    }

    func testFullSavePublishesReplayedUpdatesButKeepsFrozenDiskCursor() throws {
        let store = try makeBase()
        let log = directory.appendingPathComponent("background-replay.jsonl")
        let recorder = try DiagnosticsRecorder(url: log)
        let controller = IndexController(rootPath: root, store: store, savedFSEventsUUID: volume, diagnostics: recorder)
        defer { controller.stop() }
        try withCheckpointDirectoryLock(url) {
            controller.withStore { live in
                for i in 1...256 {
                    XCTAssertTrue(live.insert(record("new-\(i)", fileID: UInt64(30000 + i))))
                }
                live.setLastEventID(70)
            }
            controller.configurePersistence(at: url, options: PersistenceOptions(interval: 3600, overlayLimit: 200))
            let deadline = Date().addingTimeInterval(5)
            while !controller.currentStatus().isSaving && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
            XCTAssertTrue(controller.currentStatus().isSaving)
            controller.withStore { live in
                for i in 1...64 {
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
        let save = try XCTUnwrap(entries.first(where: { $0.contains("\"category\":\"save\"") }))
        XCTAssertTrue(save.contains("\"backgroundReplayCount\":\"64\""))
        XCTAssertTrue(save.contains("\"installed\":\"true\""))
        XCTAssertEqual(controller.currentStatus().checkpointEventID, 70)
        XCTAssertEqual(try reopen().lastEventID, 70)
        XCTAssertEqual(try reopen().record(at: root + "/file-64")?.logicalSize, 1)
        controller.withStore { live in
            XCTAssertEqual(live.lastEventID, 105)
            XCTAssertEqual(live.record(at: root + "/file-64")?.logicalSize, 43)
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
