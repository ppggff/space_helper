import CoreServices
import Foundation
import os
import XCTest
@testable import SpaceHelperCore

extension IndexController {
    /// Runs every segment like the maintenance loop, without pauses. False when it was stopped.
    func calibrateFully(at path: String? = nil, recordLimit: Int? = nil) -> Bool {
        var cursor: CalibrationCursor?, directories = 0, failures = 0
        while true {
            switch calibrateSegment(under: path, after: cursor, recordLimit: recordLimit) {
            case .stopped, .failed: return false
            case .waiting: Thread.sleep(forTimeInterval: 0.002)
            case .segment(let segment):
                failures = segment.installed ? 0 : failures + 1
                guard segment.installed || failures >= 50 else { continue }
                XCTAssertTrue(segment.installed, "A segment never finished")
                cursor = segment.next
                directories += segment.directories
            case .finished:
                finishCalibration(under: path, covered: true, directories: directories, duration: 0)
                return true
            }
        }
    }
}

/// A live stream that a test feeds by hand.
private final class ManualStream: FileSystemWatching {
    let latestEventID: UInt64
    let handler: ([FileSystemEvent]) -> Void

    init(since: UInt64, handler: @escaping ([FileSystemEvent]) -> Void) {
        latestEventID = since
        self.handler = handler
    }

    func start() -> Bool {
        handler([FileSystemEvent(path: "/", flags: UInt32(kFSEventStreamEventFlagHistoryDone), eventID: latestEventID)])
        return true
    }

    func stop() {}
    func flushPendingEvents() {}
}

private final class Fixture: @unchecked Sendable {
    private let files = FileManager.default
    let root = "/private/tmp/calibration-\(UUID())"
    private var stream: ManualStream?
    private var nextEvent: UInt64 = 100
    var scanFinished: (() -> Void)?
    private(set) var controller: IndexController!

    init(_ names: [String]) throws {
        try files.createDirectory(atPath: root, withIntermediateDirectories: true)
        for name in names { try write(name) }
    }

    deinit {
        controller?.stop()
        try? files.removeItem(atPath: root)
    }

    /// Indexes the current contents and starts watching them.
    func start(diagnostics: DiagnosticsRecorder? = nil) throws {
        var scanner = DirectoryScanner()
        scanner.scanFinishedObserver = { [unowned self] in scanFinished?() }
        let store = try fresh()
        store.setLastEventID(1)
        controller = IndexController(rootPath: root, store: store, savedFSEventsUUID: FSEventsWatcher.volumeUUID(for: root),
            scanner: scanner, snapshotStore: SnapshotStore(), excludedPaths: [], latency: 0.01, diagnostics: diagnostics,
            eventClock: { 1 }, watcherFactory: { [unowned self] _, since, _, handler in
                let stream = ManualStream(since: since, handler: handler)
                self.stream = stream
                return stream
            })
        try controller.start()
        settle()
    }

    func path(_ name: String) -> String { name.isEmpty ? root : root + "/" + name }

    func write(_ name: String, bytes: Int = 10) throws {
        let url = URL(fileURLWithPath: path(name))
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: bytes).write(to: url)
    }

    func move(_ old: String, _ new: String) throws { try files.moveItem(atPath: path(old), toPath: path(new)) }
    func remove(_ name: String) throws { try files.removeItem(atPath: path(name)) }

    func fresh() throws -> IndexStore {
        IndexStore(rootPath: root, records: try DirectoryScanner().scan(root: root).records)
    }

    func emit(_ names: [String], flags: Int = kFSEventStreamEventFlagItemRenamed) {
        stream?.handler(names.map { name in
            nextEvent += 1
            return FileSystemEvent(path: path(name), flags: UInt32(flags), eventID: nextEvent)
        })
    }

    func eventually(_ message: String, line: UInt = #line, _ condition: () -> Bool) {
        let deadline = Date() + 30
        while Date() < deadline {
            if condition() { return }
            Thread.sleep(forTimeInterval: 0.004)
        }
        XCTFail(message, line: line)
    }

    func settle(line: UInt = #line) {
        eventually("The event queue did not settle", line: line) {
            let status = controller.currentStatus()
            return status.eventQueueCaughtUp && status.queuedDeepScanCount == 0 && status.pendingEventCount == 0
                && status.deferredEventCount == 0
        }
    }

    func indexed(_ name: String) -> FileMetadata? { controller.withStore { $0.record(at: path(name)) } }

    func assertMatchesDisk(_ message: String = "", line: UInt = #line) throws {
        let expected = try fresh()
        controller.withStore { store in
            let live = store.records
            let records = expected.records
            for (path, record) in records {
                let found = live[path]
                XCTAssertTrue(found?.identity == record.identity && found?.kind == record.kind, "\(message) wrong or missing \(path)", line: line)
                if record.kind == .file { XCTAssertEqual(found?.logicalSize, record.logicalSize, "\(message) \(path)", line: line) }
            }
            for path in live.keys where records[path] == nil { XCTFail("\(message) stale \(path)", line: line) }
            XCTAssertEqual(store.totals(at: root), expected.totals(at: root), message, line: line)
        }
    }
}

final class CalibrationTests: XCTestCase {
    func testUnchangedCalibrationRequiresOneToOneNamesParentsAndMetadata() throws {
        let fixture = try Fixture(["a/first", "a/nested/same", "b/same", "outside/ignored"])
        let roots = [fixture.path("a"), fixture.path("b")]
        var scanner = DirectoryScanner()
        scanner.selectedChildren = Set(roots)
        let original = try fixture.fresh()
        let replacement = try scanner.buildReplacementIndex(root: fixture.root).index
        func matches(_ incoming: IndexStore, _ stop: ScanCancellation = ScanCancellation()) -> Bool {
            original.matchesCalibrationChildren(incoming, roots: roots, cancellation: stop)
        }
        XCTAssertTrue(matches(replacement))
        XCTAssertFalse(original.matchesCalibrationChildren(replacement, roots: roots + [roots[0]], cancellation: ScanCancellation()))
        let cancelled = ScanCancellation()
        cancelled.cancel()
        XCTAssertFalse(matches(replacement, cancelled))
        func edit(_ change: (IndexStore) -> Void) -> IndexStore {
            let copy = IndexStore(rootPath: fixture.root, records: Array(replacement.records.values))
            change(copy)
            return copy
        }
        XCTAssertTrue(matches(edit { _ in }))
        let same = try XCTUnwrap(replacement.record(at: fixture.path("a/nested/same")))
        XCTAssertFalse(matches(edit { $0.apply(same.replacing(path: same.path, clones: 2,
                                                             extendedFlags: same.extendedFlags)) }))
        XCTAssertFalse(matches(edit {
            $0.remove(at: same.path)
            $0.apply(same.replacing(path: fixture.path("a/same")))
        }))
        XCTAssertFalse(matches(edit {
            $0.remove(at: same.path)
            $0.apply(same.replacing(path: fixture.path("a/nested/SAME")))
        }))
        XCTAssertFalse(matches(edit { $0.remove(at: same.path) }))
        XCTAssertFalse(matches(edit { $0.apply(same.replacing(path: fixture.path("b/extra"))) }))

        // Rewriting in place leaves every parent and the number of rows intact.
        let writer = try FileHandle(forWritingTo: URL(fileURLWithPath: same.path))
        try writer.write(contentsOf: Data(repeating: 2, count: 8192))
        try writer.close()
        XCTAssertFalse(matches(try scanner.buildReplacementIndex(root: fixture.root).index))
        XCTAssertTrue(matches(replacement))
    }

    func testGroupedCalibrationKeepsLongNamesAcrossBatchesAndWorkers() throws {
        let fixture = try Fixture([])
        let parents = (0..<6).map { fixture.path("parent-\($0)") }
        for parent in parents {
            try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        }
        // Each sibling grows its name storage several times. Interleave
        // creation to exercise cross-directory lookups and partial batches.
        let suffix = String(repeating: "文件", count: 30)
        for i in 0..<1027 {
            for (j, parent) in parents.enumerated() {
                let name = "\(i)-\(j)-\(suffix)"
                try Data(repeating: UInt8(j), count: i % 23).write(to: URL(fileURLWithPath: parent + "/" + name))
            }
        }
        let original = parents[0] + "/1-0-" + suffix
        guard clonefile(original, parents[3] + "/clone", 0) == 0 else {
            throw XCTSkip("APFS clonefile unavailable")
        }
        let reference = try DirectoryScanner().buildReplacementIndex(root: fixture.root).index
        let expected = reference.records
        for workers in [1, 3] {
            var scanner = DirectoryScanner()
            scanner.workers = workers
            scanner.selectedChildren = Set(parents)
            scanner.cancellation = ScanCancellation()
            scanner.groupCalibrationReads = true
            var grouped = 0
            scanner.groupedReadObserver = { grouped = $0 }
            let (index, report) = try scanner.buildReplacementIndex(root: fixture.root)
            XCTAssertEqual(grouped, parents.count)
            XCTAssertTrue(reference.matchesCalibrationChildren(index, roots: parents, cancellation: ScanCancellation()))
            XCTAssertTrue(report.issues.isEmpty)
            let records = index.records
            XCTAssertEqual(records.count, expected.count)
            XCTAssertNil(expected.first { records[$0.key] != $0.value }?.key)
            for path in parents + [fixture.root] {
                XCTAssertEqual(index.totals(at: path), reference.totals(at: path))
            }
        }
    }

    func testGroupedCalibrationReadsAllMetadataAndRejectsChangedListings() throws {
        let fixture = try Fixture([])
        let paths = (0..<4).map { fixture.path("dir-\($0)") }
        for path in paths {
            try FileManager.default.createDirectory(atPath: path + "/child", withIntermediateDirectories: true)
        }
        for i in 0..<1025 {
            for path in paths {
                try Data().write(to: URL(fileURLWithPath: path + "/item-\(i)"))
            }
        }
        try fixture.write("dir-0/child/nested")
        try fixture.write("dir-0/item-42", bytes: 8192)
        try fixture.write("dir-1/文件-🌲", bytes: 18)
        try FileManager.default.linkItem(atPath: paths[0] + "/item-42", toPath: paths[1] + "/linked")
        guard clonefile(paths[0] + "/item-42", paths[2] + "/clone", 0) == 0 else {
            throw XCTSkip("APFS clonefile unavailable")
        }
        let sparse = try FileHandle(forWritingTo: URL(fileURLWithPath: paths[2] + "/item-77"))
        try sparse.seek(toOffset: 1_048_576)
        try sparse.write(contentsOf: Data([1]))
        try sparse.close()

        let excluded: Set = [paths[2] + "/item-81"]
        var scanner = DirectoryScanner(excludedPaths: excluded)
        scanner.selectedChildren = Set(paths)
        scanner.groupCalibrationReads = true
        let stop = ScanCancellation()
        scanner.cancellation = stop
        scanner.workers = 3
        var groups = 0
        scanner.groupedReadObserver = { count in
            XCTAssertEqual(count, 4)
            groups += 1
            if groups == 2 {
                // A directory changed after metadata lookup, before delivery.
                // Only a fresh listing can discover the new entry.
                do { try fixture.write("dir-3/new") } catch { XCTFail(String(describing: error)) }
            }
        }
        func compare() throws {
            let (index, progress) = try scanner.buildReplacementIndex(root: fixture.root)
            XCTAssertTrue(progress.issues.isEmpty)
            let reference = try DirectoryScanner(excludedPaths: excluded).buildReplacementIndex(root: fixture.root).index
            let expected = reference.records
            let actual = index.records
            XCTAssertEqual(actual.count, expected.count)
            XCTAssertFalse(reference.matchesCalibrationChildren(index, roots: paths, cancellation: ScanCancellation()))
            XCTAssertNil(expected.first { actual[$0.key] != $0.value }?.key)
            for path in paths + [fixture.root] { XCTAssertEqual(index.totals(at: path), reference.totals(at: path)) }
        }
        try compare()
        XCTAssertEqual(groups, 1)
        try compare()
        XCTAssertEqual(groups, 2)
        try FileManager.default.createSymbolicLink(atPath: paths[3] + "/link", withDestinationPath: paths[0])
        try compare()
        XCTAssertEqual(groups, 2)
        try fixture.remove("dir-3/link")
        scanner.groupedReadObserver = { _ in stop.cancel() }
        XCTAssertThrowsError(try scanner.buildReplacementIndex(root: fixture.root)) {
            guard case ScanError.cancelled = $0 else { return XCTFail("Unexpected error \($0)") }
        }
    }

    func testOverflowListingKeepsALiveChangeAfterThePrivateScan() throws {
        let fixture = try Fixture(["keep"])
        try fixture.start()
        let controller = try XCTUnwrap(fixture.controller)
        controller.comparedSegmentRecordCount = 1
        controller.calibrationDifferenceLimit = 2
        let activity = SpaceActivity(root: fixture.root)
        controller.observeActivity(activity)
        let before = controller.withStore { $0.totals(at: fixture.root)!.allocatedSize }
        let oldSize = try XCTUnwrap(fixture.indexed("keep")).allocatedSize
        for i in 0..<5 { try fixture.write("new-\(i)", bytes: 8192) }
        controller.calibrationComparisonObserver = { [unowned fixture] in
            do {
                try fixture.write("keep", bytes: 65536)
                fixture.emit(["keep"], flags: kFSEventStreamEventFlagItemModified)
                fixture.eventually("Live edit stalled") { fixture.indexed("keep")?.logicalSize == 65536 }
            } catch { XCTFail("Live edit failed") }
        }
        defer { controller.calibrationComparisonObserver = nil }
        guard case .segment(let result) = controller.calibrateSegment() else {
            return XCTFail("Missing listing")
        }
        XCTAssertTrue(result.installed && result.covered && result.isLast)
        XCTAssertFalse(result.next.includesChildren)
        fixture.settle()
        try fixture.assertMatchesDisk()
        let after = controller.withStore { $0.totals(at: fixture.root)!.allocatedSize }
        let report = activity.report(directory: fixture.root, interval: 60, byPath: true)
        XCTAssertEqual(report.net, after - before)
        // Live bytes are implicit. Only corrections have a source entry.
        let live = Int64(try XCTUnwrap(fixture.indexed("keep")).allocatedSize) - Int64(oldSize)
        XCTAssertGreaterThan(live, 0)
        XCTAssertEqual(report.sources["calibration"], after - before - live)
        XCTAssertEqual(report.net - report.correction, live)
    }

    func testOverflowRestartsWithAListingAndDoesNotSkipSiblings() throws {
        for grouped in [false, true] {
            let fixture = try Fixture(["a/keep", "b/keep", "c/keep"])
            try fixture.start()
            let controller = try XCTUnwrap(fixture.controller)
            controller.comparedSegmentRecordCount = 1
            controller.calibrationDifferenceLimit = 2
            let activity = SpaceActivity(root: fixture.root)
            controller.observeActivity(activity)
            let original = controller.withStore { $0.totals(at: fixture.root)!.allocatedSize }
            for folder in ["a", "b", "c"] {
                for i in 0..<4 { try fixture.write("\(folder)/new-\(i)", bytes: 9000) }
            }
            let cursor = grouped ? CalibrationCursor(path: fixture.root, includesChildren: false) : nil
            guard case .segment(let first) = controller.calibrateSegment(after: cursor) else {
                return XCTFail("Missing overflow listing")
            }
            XCTAssertTrue(first.installed && first.covered && !first.isLast)
            XCTAssertEqual(first.next, CalibrationCursor(path: grouped ? fixture.path("a") : fixture.root,
                                                          includesChildren: false))
            XCTAssertNil(fixture.indexed("c/new-0"))
            var position = first.next
            for _ in 0..<12 {
                fixture.settle()
                guard case .segment(let next) = controller.calibrateSegment(after: position) else {
                    return XCTFail("Lost the continuation")
                }
                XCTAssertTrue(next.installed && next.covered)
                XCTAssertNotEqual(next.next, position)
                position = next.next
                if next.isLast { break }
            }
            fixture.settle()
            try fixture.assertMatchesDisk()
            let total = controller.withStore { $0.totals(at: fixture.root)!.allocatedSize }
            let report = activity.report(directory: fixture.root, interval: 60, byPath: true)
            XCTAssertEqual(report.net, total - original)
            XCTAssertEqual(report.sources["calibration"], total - original)
        }
    }

    func testLongCallbackWaitIsRecordedOnceBeforeJournalAdmission() throws {
        let fixture = try Fixture(["first", "second"])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let diagnostics = try DiagnosticsRecorder(url: url)
        try fixture.start(diagnostics: diagnostics)
        try fixture.write("first", bytes: 500)
        try fixture.write("second", bytes: 600)
        fixture.controller.withStore { _ in
            fixture.emit(["first"], flags: kFSEventStreamEventFlagItemModified)
            fixture.emit(["second"], flags: kFSEventStreamEventFlagItemModified)
            Thread.sleep(forTimeInterval: 1.05)
        }
        fixture.settle()
        try fixture.assertMatchesDisk()
        diagnostics.flush()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let reports = try Data(contentsOf: url).split(separator: 10)
            .map { try decoder.decode(DiagnosticsEvent.self, from: $0) }
            .filter { $0.category == "slow_event_callback" }
        XCTAssertEqual(reports.count, 1)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(reports.first?.queueWaitMilliseconds), 1000)
        XCTAssertEqual(reports.first?.events, 1)
        let details = try XCTUnwrap(reports.first).details
        XCTAssertEqual(Set(details.keys), ["receivedUptime", "admittedUptime"])
        let received = try XCTUnwrap(details["receivedUptime"].flatMap(Double.init))
        let admitted = try XCTUnwrap(details["admittedUptime"].flatMap(Double.init))
        XCTAssertEqual((admitted - received) * 1000, try XCTUnwrap(reports.first?.queueWaitMilliseconds), accuracy: 0.01)
    }

    func testInvalidatedComparisonLeavesLiveIndexAndHistoryForTheRetry() throws {
        let fixture = try Fixture([])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let diagnostics = try DiagnosticsRecorder(url: url)
        for i in 0..<10_000 {
            try Data().write(to: URL(fileURLWithPath: fixture.path("private-name-\(i)")))
        }
        try fixture.start(diagnostics: diagnostics)
        let controller = try XCTUnwrap(fixture.controller)
        let activity = SpaceActivity(root: fixture.root)
        controller.observeActivity(activity)
        try fixture.write("private-name-new", bytes: 100)
        let scanned = try XCTUnwrap(DirectoryScanner().metadata(at: fixture.path("private-name-new")))
        let temporary = scanned.replacing(path: fixture.path("transient"))
        let live = scanned.replacing(path: fixture.path("live"))
        var revision: UInt64?
        controller.calibrationComparisonObserver = { [unowned controller] in
            controller.withStore { store in
                let owner = store.beginActivityBatch(source: .live)
                for _ in 0..<8_192 {
                    XCTAssertTrue(store.insert(temporary))
                    XCTAssertTrue(store.remove(at: temporary.path))
                }
                XCTAssertTrue(store.insert(live))
                store.finishActivityBatch(owner)
                revision = store.revision
            }
        }
        guard case .segment(let first) = controller.calibrateSegment() else { return XCTFail("Missing first segment") }
        controller.calibrationComparisonObserver = nil
        XCTAssertFalse(first.installed)
        XCTAssertFalse(first.covered)
        XCTAssertNotNil(revision)
        XCTAssertEqual(controller.withStore { $0.revision }, revision)
        XCTAssertEqual(fixture.indexed("live"), live)
        XCTAssertNil(fixture.indexed("private-name-new"))
        let before = activity.report(directory: fixture.root, interval: 60, byPath: true)
        XCTAssertEqual(before.net, Int64(live.allocatedSize))
        XCTAssertEqual(before.sources["calibration"] ?? 0, 0)

        XCTAssertTrue(fixture.controller.calibrateFully())
        fixture.settle()
        try fixture.assertMatchesDisk()
        diagnostics.flush()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let events = try Data(contentsOf: url).split(separator: 10).map { try decoder.decode(DiagnosticsEvent.self, from: $0) }
        let segments = events.filter { $0.category == "calibration_segment" }
        XCTAssertEqual(segments.count, 2)
        for segment in segments {
            for phase in ["scan", "comparison", "install"] {
                XCTAssertNotNil(segment.details[phase + "ProcessReadBytes"].flatMap(UInt64.init))
            }
            XCTAssertNil(segment.details["retryProcessReadBytes"])
        }
        XCTAssertEqual(segments.first?.details["installRoute"], "retryInvalidatedComparison")
        XCTAssertEqual(segments.first?.details["installed"], "false")
        let event = try XCTUnwrap(segments.last)
        XCTAssertEqual(event.details["installRoute"], "compared")
        XCTAssertEqual(event.details["installed"], "true")
        XCTAssertEqual(event.details["concurrentWork"], "0")
        XCTAssertGreaterThan(try XCTUnwrap(event.details["differenceWork"].flatMap(Int.init)), 0)
        for field in ["scanMilliseconds", "comparisonMilliseconds", "installMilliseconds", "replayMilliseconds"] {
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(event.details[field].flatMap(Double.init)), 0)
        }
        XCTAssertFalse(event.details.values.contains { $0.contains("private-name") || $0.contains(fixture.root) })
    }

    private let tree = ["a/keep", "a/d/one", "a/d/two", "a/file", "b/other", "c/x/1", "c/y/2", "c/z/3", "top"]

    /// Blocks the next scan after it has read the disk, runs `body`, then lets it install.
    private func duringScan(_ fixture: Fixture, start: @escaping @Sendable () -> Void, body: () throws -> Void) throws {
        let scanned = DispatchSemaphore(value: 0), install = DispatchSemaphore(value: 0), lock = NSLock()
        var isFirst = true
        fixture.scanFinished = {
            guard lock.withLock({ defer { isFirst = false }; return isFirst }) else { return }
            scanned.signal()
            _ = install.wait(timeout: .now() + 20)
        }
        let done = expectation(description: "scan")
        DispatchQueue.global().async { start(); done.fulfill() }
        XCTAssertEqual(scanned.wait(timeout: .now() + 10), .success)
        defer { install.signal() }
        try body()
        install.signal()
        wait(for: [done], timeout: 20)
    }

    private func moveOut(_ fixture: Fixture) throws {
        try fixture.move("a/d", "b/d")
        try fixture.move("a/file", "b/file")
        fixture.emit(["a/d", "b/d", "a/file", "b/file"])
        // Later listings of the parent would repair the index. Let them finish first.
        fixture.eventually("The move was not indexed") {
            fixture.indexed("b/file") != nil && fixture.controller.currentStatus().deferredEventCount == 0
        }
    }

    func testItemsMovedOutDuringDeepScanStayAtTheirDestination() throws {
        let fixture = try Fixture(tree)
        try fixture.start()
        try duringScan(fixture, start: { fixture.emit(["a"], flags: kFSEventStreamEventFlagMustScanSubDirs) }) { try moveOut(fixture) }
        fixture.settle()
        try fixture.assertMatchesDisk()
    }

    func testItemsMovedOutDuringCalibrationStayAtTheirDestination() throws {
        let fixture = try Fixture(tree)
        try fixture.start()
        try duringScan(fixture, start: { _ = fixture.controller.calibrateFully(at: fixture.path("a")) }) { try moveOut(fixture) }
        fixture.settle()
        try fixture.assertMatchesDisk()
    }

    func testEventsAndSavesContinueDuringCalibration() throws {
        let fixture = try Fixture(tree)
        try fixture.start()
        let url = URL(fileURLWithPath: fixture.root + "-index.shidx")
        defer {
            fixture.controller.stop()
            for file in [url, SnapshotStore.deltaURL(for: url)] { try? FileManager.default.removeItem(at: file) }
        }
        let controller = fixture.controller!
        controller.configurePersistence(at: url, options: PersistenceOptions(interval: 0.05, initialSaveDelay: 0))
        fixture.eventually("No first save") { controller.currentStatus().completedSaveCount > 0 && !controller.currentStatus().isSaving }
        try duringScan(fixture, start: { XCTAssertTrue(controller.calibrateFully()) }) {
            let saves = controller.currentStatus().completedSaveCount
            try fixture.write("a/new", bytes: 50)
            try fixture.move("a/file", "a/renamed")
            try fixture.remove("b/other")
            fixture.emit(["a/new", "a/file", "a/renamed", "b/other"])
            fixture.eventually("Calibration held back live changes") {
                fixture.indexed("a/new")?.logicalSize == 50 && fixture.indexed("a/renamed") != nil
                    && fixture.indexed("a/file") == nil && fixture.indexed("b/other") == nil
            }
            fixture.eventually("Calibration held back a due save") {
                controller.currentStatus().completedSaveCount > saves && controller.savedRevision() == controller.withStore { $0.revision }
            }
            XCTAssertTrue(controller.currentStatus().eventQueueCaughtUp)
        }
        fixture.settle()
        try fixture.assertMatchesDisk()
    }

    func testReadsRunWhileAResultIsInstalled() throws {
        let fixture = try Fixture(tree)
        try fixture.start()
        let controller = fixture.controller!
        let before = controller.withStore { $0.recordCount }
        for index in 0..<4_000 { try fixture.write("a/unseen-\(index % 20)/file-\(index)", bytes: 1) }
        let finished = OSAllocatedUnfairLock(initialState: false), done = DispatchSemaphore(value: 0)
        var counts = Set<Int>()
        Thread.detachNewThread {
            while !finished.withLock({ $0 }) { counts.insert(controller.withPresentationStore { $0.recordCount }) }
            done.signal()
        }
        XCTAssertTrue(controller.calibrateFully(at: fixture.path("a")))
        finished.withLock { $0 = true }
        done.wait()
        let after = controller.withStore { $0.recordCount }
        XCTAssertEqual(after, before + 4_020)
        XCTAssertTrue(counts.contains { $0 > before && $0 < after }, "\(counts.count) different states")
        fixture.settle()
        try fixture.assertMatchesDisk()
    }

    func testRequestedScansRunBetweenSegments() throws {
        let fixture = try Fixture(tree)
        try fixture.start()
        let controller = fixture.controller!
        try duringScan(fixture, start: { _ = controller.calibrateSegment(under: fixture.path("a")) }) {
            try fixture.write("b/unseen")
            fixture.emit(["b"], flags: kFSEventStreamEventFlagMustScanSubDirs)
            fixture.eventually("The scan was not queued") { controller.currentStatus().queuedDeepScanCount == 1 }
            guard case .waiting = controller.calibrateSegment(under: fixture.path("c")) else {
                return XCTFail("A second segment overtook a requested scan")
            }
            XCTAssertNil(fixture.indexed("b/unseen"))
        }
        fixture.settle()
        XCTAssertNotNil(fixture.indexed("b/unseen"))
        try fixture.assertMatchesDisk()
    }

    func testReplacedAndRemovedRootsKeepNewerState() throws {
        let fixture = try Fixture(tree)
        try fixture.start()
        try duringScan(fixture, start: { _ = fixture.controller.calibrateFully(at: fixture.path("c"), recordLimit: 3) }) {
            try fixture.remove("c/x")
            try fixture.write("c/x/replacement")
            try fixture.remove("c/y")
            // Only the listing of the parent reports what happened.
            fixture.emit(["c"], flags: 0)
            fixture.eventually("The listing was not applied") { fixture.indexed("c/y") == nil }
        }
        fixture.settle()
        try fixture.assertMatchesDisk()
    }

    func testSegmentIsNotInstalledIntoAReplacedDirectory() throws {
        let fixture = try Fixture(tree)
        try fixture.start()
        let controller = fixture.controller!
        guard case .segment(let listing) = controller.calibrateSegment(under: fixture.path("c"), recordLimit: 1),
              !listing.next.includesChildren else { return XCTFail("The directory was not split") }
        try duringScan(fixture, start: {
            guard case .segment(let children) = controller.calibrateSegment(under: fixture.path("c"), after: listing.next, recordLimit: 1) else {
                return XCTFail("The scan did not run")
            }
            XCTAssertFalse(children.installed)
        }) {
            try fixture.move("c", "old")
            try fixture.write("c/x/1")
            fixture.emit(["c", "old"])
            fixture.eventually("The replacement was not indexed") { fixture.indexed("old") != nil }
        }
        fixture.settle()
        try fixture.assertMatchesDisk()
    }

    /// The events of the parent are outside the segment, so nothing in the replay would remove it again.
    func testRemovedSiblingInTheSameSegmentStaysRemoved() throws {
        let fixture = try Fixture(tree)
        try fixture.start()
        let controller = fixture.controller!
        guard case .segment(let listing) = controller.calibrateSegment(under: fixture.path("c"), recordLimit: 5),
              !listing.next.includesChildren else { return XCTFail("The directory was not split") }
        try duringScan(fixture, start: {
            _ = controller.calibrateSegment(under: fixture.path("c"), after: listing.next, recordLimit: 5)
        }) {
            try fixture.remove("c/y")
            fixture.emit(["c"], flags: 0)
            fixture.eventually("The listing was not applied") { fixture.indexed("c/y") == nil }
        }
        fixture.settle()
        try fixture.assertMatchesDisk()
    }

    func testMissingRootKeepsTheIndex() throws {
        for limit in [1, 1000] {
            let fixture = try Fixture(tree)
            try fixture.start()
            let before = fixture.controller.withStore { $0.records }
            let moved = fixture.root + "-moved"
            try FileManager.default.moveItem(atPath: fixture.root, toPath: moved)
            defer { try? FileManager.default.removeItem(atPath: moved) }
            guard case .failed = fixture.controller.calibrateSegment(recordLimit: limit) else { return XCTFail("limit \(limit)") }
            XCTAssertEqual(fixture.controller.withStore { $0.records }, before)
        }
    }

    func testNormalChangesDuringCalibrationAreNotCorrections() throws {
        let changes: [(String, [String], (Fixture) throws -> Void)] = [
            ("moved in", ["b/d", "a/in"], { try $0.move("b/d", "a/in") }),
            ("moved in, seen by listing", ["b", "a"], { try $0.move("b/d", "a/in") }),
            ("moved inside", ["a/big", "a/other"], { try $0.move("a/big", "a/other") }),
            ("created", ["a/new", "a/new/file"], { try $0.write("a/new/file", bytes: 3_000_000) }),
            ("created before the scan", ["a/new"], { try $0.write("a/new/file", bytes: 3_000_000) }),
            ("grown", ["a/keep"], { try $0.write("a/keep", bytes: 4_000_000) }),
            ("removed", ["a/big"], { try $0.remove("a/big") }),
        ]
        for (name, events, change) in changes {
            let fixture = try Fixture(tree)
            try fixture.write("b/d/one", bytes: 5_000_000)
            try fixture.write("a/big/one", bytes: 6_000_000)
            try fixture.start()
            let controller = fixture.controller!
            let activity = SpaceActivity(root: fixture.root)
            controller.observeActivity(activity)
            let before = controller.withStore { $0.totals(at: fixture.root)?.allocatedSize ?? 0 }
            let results = Result(), isEarly = name.hasSuffix("before the scan")
            if isEarly { try change(fixture) }
            try duringScan(fixture, start: {
                guard case .segment(let result) = controller.calibrateSegment(under: fixture.path("a")) else { return }
                results.deviation = result.deviation
            }) {
                if !isEarly { try change(fixture) }
                fixture.emit(events, flags: events.contains("a") ? 0 : kFSEventStreamEventFlagItemRenamed)
                Thread.sleep(forTimeInterval: 0.05)
                fixture.eventually("\(name) was not indexed") {
                    let status = controller.currentStatus()
                    return status.pendingEventCount == 0 && status.deferredEventCount == 0
                }
            }
            fixture.settle()
            try fixture.assertMatchesDisk(name)
            XCTAssertEqual(results.deviation, 0, name)
            let after = controller.withStore { $0.totals(at: fixture.root)?.allocatedSize ?? 0 }
            let buckets = activity.directoryBuckets(interval: 604_800, now: Date())
            XCTAssertEqual(buckets.reduce(0) { $0 + ($1.amount(fixture.root) ?? 0) }, after - before, name)
            XCTAssertEqual(buckets.reduce(0) { $0 + $1.correction(fixture.root) }, 0, name)
        }
    }

    func testVerifiedIssuesAreClearedWithoutAnotherScan() throws {
        for limit in [1, 1000] {
            let fixture = try Fixture(tree)
            try fixture.start()
            let controller = fixture.controller!
            controller.withStore { store in
                for name in ["", "top", "c/x"] { store.coverage.retryPaths[fixture.path(name)] = EIO }
            }
            guard case .segment(let first) = controller.calibrateSegment(recordLimit: limit) else { return XCTFail("limit \(limit)") }
            XCTAssertEqual(first.next.includesChildren, limit == 1000)
            XCTAssertEqual(controller.currentStatus().queuedDeepScanCount, 0, "limit \(limit): the whole location was scanned at once")
            XCTAssertTrue(controller.calibrateFully(recordLimit: limit))
            XCTAssertEqual(controller.withStore { $0.uncoveredPaths(under: fixture.root) }, [], "limit \(limit)")
        }
    }

    func testRepairsUnreportedChangesInEverySegment() throws {
        for limit in [1, 3, 1000] {
            let fixture = try Fixture(tree)
            try fixture.start()
            try fixture.write("a/d/one", bytes: 9000)
            try fixture.write("c/new/deep/file", bytes: 5000)
            try fixture.remove("c/y")
            try fixture.remove("b")
            try fixture.write("b")
            try fixture.write("top", bytes: 1)
            try fixture.write("top2")
            var deviation: Int64 = 0, cursor: CalibrationCursor?
            scan: while true {
                switch fixture.controller.calibrateSegment(after: cursor, recordLimit: limit) {
                case .segment(let segment):
                    XCTAssertTrue(segment.installed && segment.covered)
                    deviation += segment.deviation
                    cursor = segment.next
                case .waiting: usleep(1000)
                case .finished: break scan
                case .stopped, .failed: return XCTFail("stopped")
                }
            }
            XCTAssertGreaterThan(deviation, 0)
            fixture.settle()
            try fixture.assertMatchesDisk("limit \(limit)")
        }
    }

    func testUnreadableDirectoriesKeepTheirContents() throws {
        for limit in [1, 1000] {
            let fixture = try Fixture(tree)
            try fixture.start()
            XCTAssertEqual(chmod(fixture.path("c"), 0), 0)
            defer { chmod(fixture.path("c"), 0o700) }
            _ = fixture.controller.calibrateFully(recordLimit: limit)
            fixture.settle()
            XCTAssertNotNil(fixture.indexed("c/x/1"), "limit \(limit)")
            XCTAssertTrue(fixture.controller.currentStatus().hasIncompleteSubtrees, "limit \(limit)")
            chmod(fixture.path("c"), 0o700)
            try fixture.write("c/x/1", bytes: 77)
            _ = fixture.controller.calibrateFully(recordLimit: limit)
            fixture.settle()
            XCTAssertFalse(fixture.controller.currentStatus().hasIncompleteSubtrees, "limit \(limit)")
            try fixture.assertMatchesDisk("limit \(limit)")
        }
    }

    func testSegmentsVisitEveryDirectoryOnceAndSurviveChanges() {
        var random = Random(seed: 7)
        for round in 0..<60 {
            let store = IndexStore(rootPath: "/r")
            var directories = ["/r"], id: UInt64 = 1
            func add(_ path: String, _ kind: ItemKind) {
                id += 1
                XCTAssertTrue(store.apply(FileMetadata(path: path, identity: FileIdentity(deviceID: 1, fileID: id), physicalDeviceID: 1, kind: kind,
                    logicalSize: 1, allocatedSize: 1, dataAllocatedSize: 1, linkCount: 1, cloneID: nil, cloneReferenceCount: 0,
                    flags: 0, extendedFlags: 0, modificationSeconds: 1, modificationNanoseconds: 0)))
            }
            add("/r", .directory)
            for number in 0..<Int.random(in: 1...60, using: &random) {
                let parent = directories.randomElement(using: &random)!
                let path = parent + "/" + String(number, radix: 36)
                let isDirectory = Bool.random(using: &random)
                add(path, isDirectory ? .directory : .file)
                if isDirectory { directories.append(path) }
            }
            let limit = Int.random(in: 1...20, using: &random)
            var seen: [String: Int] = [:], cursor: CalibrationCursor?, removed = Set<String>()
            while let segment = store.nextCalibrationSegment(under: "/r", after: cursor, limit: limit) {
                for root in segment.roots {
                    if segment.scope == .listing { seen[root, default: 0] += 1; continue }
                    for path in store.subtreePaths(under: root) where store.kind(at: path) == .directory { seen[path, default: 0] += 1 }
                }
                guard segment.next != cursor else { XCTFail("No progress in round \(round)"); break }
                cursor = segment.next
                if round % 2 == 1, let victim = directories.dropFirst().randomElement(using: &random), store.kind(at: victim) == .directory {
                    removed.formUnion(store.subtreePaths(under: victim))
                    store.remove(at: victim)
                }
            }
            for path in directories where !removed.contains(path) { XCTAssertEqual(seen[path], 1, "round \(round) limit \(limit) \(path)") }
            XCTAssertFalse(seen.values.contains { $0 > 1 }, "round \(round)")
        }
    }

    /// Changes on disk interleave with every stage of a calibration, and their
    /// events arrive at once, in a later batch, or after the calibration.
    func testRandomChangesDuringCalibrationMatchAFreshScan() throws {
        let environment = ProcessInfo.processInfo.environment
        let first = UInt64(environment["CALIBRATION_SEED"] ?? "") ?? 1
        let count = Int(environment["CALIBRATION_ROUNDS"] ?? "") ?? 24
        DispatchQueue.concurrentPerform(iterations: count) { index in
            let seed = first + UInt64(index)
            do { try randomRound(seed) } catch { XCTFail("seed \(seed): \(error)") }
        }
    }

    private func randomRound(_ seed: UInt64) throws {
        var random = Random(seed: seed)
        let names = (0..<5).map { "n\($0)" }
        func randomPath() -> String {
            (0..<Int.random(in: 1...4, using: &random)).map { _ in names.randomElement(using: &random)! }.joined(separator: "/")
        }
        let fixture = try Fixture([])
        func exists(_ name: String, directory: Bool? = nil) -> Bool {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: fixture.path(name), isDirectory: &isDirectory) else { return false }
            return directory == nil || isDirectory.boolValue == directory
        }
        /// Returns the paths that the system would report.
        func change() -> [String] {
            let target = randomPath(), other = randomPath()
            switch Int.random(in: 0..<10, using: &random) {
            case 0..<4:
                guard !exists(target, directory: true) else { return [] }
                var reported = [target], parent = (target as NSString).deletingLastPathComponent
                while !parent.isEmpty, !exists(parent) {
                    reported.append(parent)
                    parent = (parent as NSString).deletingLastPathComponent
                }
                return (try? fixture.write(target, bytes: Int.random(in: 1...20_000, using: &random))) == nil ? [] : reported
            case 4, 5:
                return exists(target) && (try? fixture.remove(target)) != nil ? [target] : []
            default:
                guard exists(target), !exists(other), (try? fixture.move(target, other)) != nil else { return [] }
                return [target, other]
            }
        }
        for _ in 0..<60 { _ = change() }
        try fixture.start()
        for _ in 0..<Int.random(in: 0...6, using: &random) { _ = change() }
        let flags = seed % 2 == 0 ? 0 : kFSEventStreamEventFlagItemRenamed
        var held: [String] = []
        // Requested scans finish on their own threads.
        let lock = NSLock()
        func churn() {
            lock.lock()
            defer { lock.unlock() }
            for _ in 0..<Int.random(in: 0...4, using: &random) { held += change() }
            if Bool.random(using: &random) {
                fixture.emit(held, flags: flags)
                held = []
            }
        }
        fixture.scanFinished = churn
        var cursor: CalibrationCursor?, failures = 0
        let limit = Int.random(in: 1...25, using: &random)
        scan: while true {
            let step = fixture.controller.calibrateSegment(after: cursor, recordLimit: limit)
            switch step {
            case .segment(let segment):
                failures = segment.installed ? 0 : failures + 1
                if segment.installed || failures > 20 { cursor = segment.next }
                fixture.controller.withStore { _ in churn() }
            case .waiting: usleep(500)
            case .finished: break scan
            case .stopped, .failed: return XCTFail("stopped")
            }
        }
        lock.withLock {
            fixture.emit(held, flags: flags)
            held = []
        }
        // Later scans still change the disk, and report it at once.
        fixture.scanFinished = nil
        fixture.settle()
        try fixture.assertMatchesDisk("seed \(seed)")
    }
}

private final class Result: @unchecked Sendable {
    /// Read only after the scan that sets it.
    var deviation: Int64 = -1
}

private struct Random: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}
