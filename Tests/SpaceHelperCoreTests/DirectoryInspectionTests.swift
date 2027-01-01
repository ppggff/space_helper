import CoreServices
import XCTest
@testable import SpaceHelperCore

private final class QuietStream: FileSystemWatching {
    let latestEventID: UInt64
    let handler: ([FileSystemEvent]) -> Void
    init(_ since: UInt64, _ handler: @escaping ([FileSystemEvent]) -> Void) {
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

final class DirectoryInspectionTests: XCTestCase {
    // O_NOFOLLOW_ANY rejects the /var symlink that Foundation may retain
    // even after resolving the default temporary directory.
    private let root = URL(fileURLWithPath: "/private/tmp/space-helper-inspection-\(UUID())")
    private var folder: URL { root.appendingPathComponent("wide") }
    private var biggest: URL { folder.appendingPathComponent("largest") }
    private var controller: IndexController!

    override func tearDownWithError() throws {
        controller?.stop()
        try FileManager.default.removeItem(at: root)
    }

    private func prepare(count: Int = 1024, external: Bool = false, link: Bool = false) throws -> FileMetadata {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for i in 0..<count { try Data().write(to: folder.appendingPathComponent("f\(i)")) }
        try Data(repeating: 2, count: 8192).write(to: biggest)
        if link { try FileManager.default.linkItem(at: biggest, to: folder.appendingPathComponent("other")) }
        let store = try fresh()
        store.setLastEventID(1)
        controller = IndexController(rootPath: root.path, store: store, savedFSEventsUUID: "test-journal",
            scanner: DirectoryScanner(), snapshotStore: SnapshotStore(), excludedPaths: [], latency: 0.01,
            diagnostics: nil, eventClock: { 1 }, watcherFactory: { _, since, _, handler in QuietStream(since, handler) })
        controller.readJournalID = { _ in "test-journal" }
        if external { controller.requiredVolume = try XCTUnwrap(RootIdentity.read(root.path)?.volumeUUID) }
        try controller.start()
        for _ in 0..<500 where !controller.currentStatus().eventQueueCaughtUp { usleep(2000) }
        XCTAssertTrue(controller.currentStatus().eventQueueCaughtUp)
        return try XCTUnwrap(controller.withStore { $0.record(at: folder.path) })
    }

    private func fresh() throws -> IndexStore {
        IndexStore(rootPath: root.path, records: try DirectoryScanner().scan(root: root.path).records)
    }

    func testStableScreenCannotCertifyOrMutateAndLargestRewriteEscalates() throws {
        let directory = try prepare()
        let revision = controller.withStore { $0.revision }
        let before = controller.currentStatus()
        XCTAssertEqual(controller.inspectDirectory(directory, phase: 3), .unchanged)
        XCTAssertEqual(controller.withStore { $0.revision }, revision)
        XCTAssertEqual(controller.currentStatus().lastCalibrationDate, before.lastCalibrationDate)
        XCTAssertEqual(controller.currentStatus().processedEventID, before.processedEventID)
        try Data(repeating: 3, count: 65_536).write(to: biggest)
        XCTAssertEqual(controller.inspectDirectory(directory, phase: 3), .needsCalibration)
        XCTAssertEqual(controller.withStore { $0.revision }, revision)
        XCTAssertTrue(controller.calibrateFully(at: folder.path))
        let expected = try fresh()
        XCTAssertEqual(controller.withStore { $0.records }, expected.records)
        XCTAssertEqual(controller.withStore { $0.totals(at: root.path) }, expected.totals(at: root.path))
    }

    func testRotatingProbeFindsSilentGrowthEvenWithUnchangedDirectory() throws {
        let directory = try prepare()
        try Data(repeating: 4, count: 4096).write(to: folder.appendingPathComponent("f123"))
        let results = (0..<11).map { controller.inspectDirectory(directory, phase: $0) }
        XCTAssertTrue(results.contains(.unchanged))
        XCTAssertTrue(results.contains(.needsCalibration))
        XCTAssertTrue(controller.calibrateFully(at: folder.path))
        let expected = try fresh()
        XCTAssertEqual(controller.withStore { $0.records }, expected.records)
        XCTAssertEqual(controller.withStore { $0.totals(at: root.path) }, expected.totals(at: root.path))
    }

    func testReplacementWithSameNameAndRestoredParentTimeEscalates() throws {
        let directory = try prepare()
        let file = folder.appendingPathComponent("f123")
        try Data().write(to: file, options: .atomic)
        var times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)),
                     timespec(tv_sec: Int(directory.modificationSeconds), tv_nsec: Int(directory.modificationNanoseconds))]
        XCTAssertEqual(utimensat(AT_FDCWD, folder.path, &times, 0), 0)
        XCTAssertEqual(controller.inspectDirectory(directory, phase: 0), .needsCalibration)
    }

    func testSmallDirectoryTakesDetailedPath() throws {
        let directory = try prepare(count: 3)
        XCTAssertEqual(controller.inspectDirectory(directory, phase: 0), .needsCalibration)
    }

    func testSharedAllocationRequiresDetailedComparison() throws {
        let directory = try prepare(link: true)
        XCTAssertEqual(controller.inspectDirectory(directory, phase: 0), .needsCalibration)
    }

    func testLostRootWhileCheckingCannotConfirmOrPublish() throws {
        let directory = try prepare()
        let revision = controller.withStore { $0.revision }
        let original = controller.readRoot
        var checks = 0
        controller.readRoot = { path in
            checks += 1
            return checks == 1 ? original(path) : nil
        }
        defer { controller.readRoot = original }
        XCTAssertEqual(controller.inspectDirectory(directory, phase: 0), .interrupted)
        XCTAssertEqual(controller.withStore { $0.revision }, revision)
    }

    func testQuietExternalDiskRejectedBeforeRootProbe() throws {
        let directory = try prepare(count: 3, external: true)
        controller.readRoot = { _ in XCTFail("No disk access while idle"); return nil }
        XCTAssertEqual(controller.inspectDirectory(directory, phase: 0), .interrupted)
    }
}
