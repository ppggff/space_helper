import DiskImageFixtures
import CoreServices
import Darwin
import os
import XCTest
@testable import SpaceHelperCore

private final class ManualStream: FileSystemWatching {
    let since: UInt64
    let handler: ([FileSystemEvent]) -> Void
    var replay: [FileSystemEvent] = []

    init(since: UInt64, handler: @escaping ([FileSystemEvent]) -> Void) {
        self.since = since
        self.handler = handler
    }

    func start() -> Bool {
        if since != UInt64(kFSEventStreamEventIdSinceNow) {
            handler(replay + [FileSystemEvent(path: "/", flags: UInt32(kFSEventStreamEventFlagHistoryDone),
                                               eventID: replay.last?.eventID ?? since)])
        }
        return true
    }
    func stop() {}
    func flushPendingEvents() {}
    var latestEventID: UInt64 { replay.last?.eventID ?? since }
}

/// A small APFS disk image. Its mount point is an ordinary folder, which stays
/// behind as an empty one when the disk is ejected.
final class TestDisk {
    let image: URL
    let mountPoint: String
    private var attachedPath: String?

    init(in folder: URL, name: String, mountPoint: String, fileSystem: String = "APFS") throws {
        image = folder.appendingPathComponent(name + ".dmg")
        self.mountPoint = mountPoint
        try TestImage.run(["create", "-size", "20m", "-fs", fileSystem, "-volname", name, "-quiet", image.path])
    }

    func attach(at path: String? = nil) throws {
        let path = path ?? mountPoint
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        try TestImage.run(["attach", image.path, "-mountpoint", path, "-nobrowse", "-quiet"])
        attachedPath = path
    }

    func detach(at path: String? = nil, force: Bool = true) throws {
        if force {
            try TestImage.forceDetach(image, at: path ?? mountPoint)
        } else {
            try TestImage.run(["detach", path ?? mountPoint, "-quiet"])
        }
        attachedPath = nil
    }

    func detachIfNeeded() throws {
        if let attachedPath { try detach(at: attachedPath) }
    }
}

final class RootAvailabilityTests: XCTestCase {
    private enum Loss: CaseIterable { case ejected, forced, folderRemoved, otherDisk }
    private struct Contents: Equatable {
        let records: [String: FileMetadata]
        let totals: DirectoryTotals?
        let net: Int64
        let gap: Bool
        let cursor: UInt64
        var interrupted: Self { Self(records: records, totals: totals, net: net, gap: true, cursor: cursor) }
    }

    private var folder: URL!
    private var mount: String { folder.path + "/mnt" }
    private var disk: TestDisk!
    private var other: TestDisk?
    private var stream: ManualStream?
    private var controller: IndexController!
    private var activity: SpaceActivity!
    private let scanStarted = Hook()
    private let scanFinished = Hook()

    private final class Hook: @unchecked Sendable {
        private let lock = NSLock()
        private var action: (() -> Void)?
        /// Runs once, on the thread that reaches the hook.
        func arm(_ action: @escaping () -> Void) { lock.withLock { self.action = action } }
        func fire() {
            let action = lock.withLock { () -> (() -> Void)? in
                defer { self.action = nil }
                return self.action
            }
            action?()
        }
    }

    override func setUpWithError() throws {
        folder = URL(fileURLWithPath: "/private/tmp/root-availability-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        disk = try TestDisk(in: folder, name: "First", mountPoint: mount)
        try disk.attach()
        for name in ["a/one", "a/two", "b/c/three", "four"] { try write(name, bytes: 200_000) }
    }

    override func tearDownWithError() throws {
        controller?.stop()
        controller = nil
        // A failed assertion or operation can leave either image at a different mount point.
        var failure: Error?
        for image in [disk, other].compactMap({ $0 }) {
            do { try image.detachIfNeeded() }
            catch { failure = error }
        }
        if let failure { throw failure }
        try FileManager.default.removeItem(at: folder)
    }

    private func path(_ name: String) -> String { mount + "/" + name }

    private func write(_ name: String, bytes: Int) throws {
        let url = URL(fileURLWithPath: path(name))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: bytes).write(to: url)
    }

    private func fresh() throws -> IndexStore {
        IndexStore(rootPath: mount, records: try DirectoryScanner().scan(root: mount).records)
    }

    private func start(journal: String? = "journal", store saved: IndexStore? = nil, readRoot: ((String) -> RootIdentity?)? = nil,
                       onListing: ((String) -> Void)? = nil, replay: [FileSystemEvent] = []) throws {
        var scanner = DirectoryScanner()
        scanner.scanStartedObserver = { [scanStarted] in scanStarted.fire() }
        scanner.scanFinishedObserver = { [scanFinished] in scanFinished.fire() }
        scanner.inlineReadStartedObserver = onListing
        scanner.deferredReadFinishedObserver = onListing
        let store = try saved ?? fresh()
        if saved == nil { store.setLastEventID(10) }
        controller = IndexController(rootPath: store.rootPath, store: store, savedFSEventsUUID: "journal", scanner: scanner,
            snapshotStore: SnapshotStore(), excludedPaths: [], latency: 0.01, diagnostics: nil, eventClock: { 10 },
            watcherFactory: { [unowned self] _, since, _, handler in
                let stream = ManualStream(since: since, handler: handler)
                stream.replay = replay
                self.stream = stream
                return stream
            })
        controller.readJournalID = { _ in journal }
        controller.rootCheckInterval = 0.05
        controller.requiredVolume = try XCTUnwrap(RootIdentity.read(mount)?.volumeUUID)
        if let readRoot { controller.readRoot = readRoot }
        activity = SpaceActivity(root: store.rootPath)
        controller.observeActivity(activity)
        try controller.start()
        XCTAssertTrue(waitUntil { self.controller.currentStatus().eventQueueCaughtUp })
    }

    private func emit(_ names: [String], flags: Int = kFSEventStreamEventFlagItemRemoved, id: UInt64) {
        stream?.handler(names.map { FileSystemEvent(path: $0.isEmpty ? mount : path($0), flags: UInt32(flags), eventID: id) })
    }

    private func contents() -> Contents {
        let report = activity.report(directory: mount, interval: 604_800)
        return controller.withStore {
            Contents(records: $0.records, totals: $0.totals(at: mount), net: report.net, gap: report.gap, cursor: $0.lastEventID)
        }
    }

    private func waitUntil(timeout: TimeInterval = 30, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.005)
        }
        return condition()
    }

    // Only the replacement and device number tests need a second image. An
    // unrelated setup eject can fail before the root under test even exists.
    private func secondDisk() throws -> TestDisk {
        if let other { return other }
        let image = try TestDisk(in: folder, name: "Second", mountPoint: mount)
        other = image
        return image
    }

    private func lose(_ loss: Loss) throws {
        try disk.detach(force: loss != .ejected)
        switch loss {
        case .ejected, .forced: break
        case .folderRemoved: XCTAssertEqual(rmdir(mount), 0)
        case .otherDisk:
            try secondDisk().attach()
            try write("stranger", bytes: 300_000)
        }
    }

    private func restore(_ loss: Loss) throws {
        if loss == .otherDisk { try XCTUnwrap(other).detach() }
        try disk.attach()
    }

    // Scan and event hooks cannot throw. Report a fixture failure where it
    // happened instead of checking the index after a missed disconnect.
    private func inject(_ loss: Loss) {
        do { try lose(loss) }
        catch { XCTFail("Failed to simulate \(loss): \(error)") }
    }

    private var unavailable: Bool { controller.currentStatus().isRootUnavailable }

    /// Everything the index hears after the disk is gone.
    private func emitTrailingEvents() {
        emit(["a", "a/one", "b/c", "four", "stranger"], id: 21)
        emit([""], flags: kFSEventStreamEventFlagMustScanSubDirs, id: 22)
        emit([""], flags: kFSEventStreamEventFlagRootChanged, id: 23)
    }

    private func check(_ loss: Loss, _ moment: String, before: Contents) throws {
        XCTAssertTrue(waitUntil { self.unavailable }, "\(loss) \(moment)")
        emitTrailingEvents()
        XCTAssertFalse(controller.applyAllocationProbe(expected: try XCTUnwrap(before.records[path("four")]), observed: nil))
        Thread.sleep(forTimeInterval: 0.15)
        // Only the interruption is added to the history.
        XCTAssertEqual(contents(), before.interrupted, "\(loss) \(moment)")
        XCTAssertTrue(controller.coverageIssues().isEmpty, "\(loss) \(moment)")
        let saved = folder.appendingPathComponent("saved.shidx")
        try controller.saveSnapshot(to: saved)
        let snapshot = try SnapshotStore().load(from: saved, expectedRoot: mount)
        XCTAssertEqual(SnapshotStore().store(from: snapshot).records, before.records, "\(loss) \(moment)")
        XCTAssertEqual(snapshot.lastEventID, before.cursor, "\(loss) \(moment)")
    }

    func testLosingTheDiskWhileIdleChangesNothing() throws {
        for loss in Loss.allCases {
            try start()
            let before = contents()
            try lose(loss)
            emitTrailingEvents()
            try check(loss, "idle", before: before)
            controller.stop()
            try restore(loss)
        }
    }

    /// The first events were read while the disk was there. The disk goes away
    /// before their result reaches the index.
    func testLosingTheDiskDuringAnEventBatchChangesNothing() throws {
        for loss in Loss.allCases {
            let beforeCheck = Hook()
            try start(readRoot: { beforeCheck.fire(); return RootIdentity.read($0) })
            let before = contents()
            beforeCheck.arm { self.inject(loss) }
            emit(["a/one", "four", "b"], flags: kFSEventStreamEventFlagItemModified, id: 20)
            try check(loss, "batch", before: before)
            controller.stop()
            try restore(loss)
        }
    }

    func testLosingTheDiskWhileAScanStartsChangesNothing() throws { try loseDuringScan(at: scanStarted) }
    func testLosingTheDiskBeforeAScanIsInstalledChangesNothing() throws { try loseDuringScan(at: scanFinished) }

    private func loseDuringScan(at moment: Hook) throws {
        for loss in Loss.allCases {
            try start()
            let before = contents()
            // The root timer can notice the detach before the scanner's hook
            // has finished attaching the replacement. Do not restore the first
            // disk or tear down the fixture while that hook is still running.
            let changed = expectation(description: "finish changing the mounted disk")
            moment.arm {
                self.inject(loss)
                changed.fulfill()
            }
            emit([""], flags: kFSEventStreamEventFlagMustScanSubDirs, id: 20)
            wait(for: [changed], timeout: 30)
            try check(loss, "scan", before: before)
            controller.stop()
            try restore(loss)
        }
    }

    func testLosingTheDiskDuringCalibrationChangesNothing() throws {
        for loss in [Loss.forced, .otherDisk] {
            for finished in [false, true] {
                try start()
                let before = contents()
                (finished ? scanFinished : scanStarted).arm { self.inject(loss) }
                _ = controller.calibrateSegment()
                try check(loss, "calibration", before: before)
                controller.stop()
                try restore(loss)
            }
        }
    }

    /// Shows that the tests above depend on the check.
    func testWithoutTheCheckTheIndexLosesItsContents() throws {
        let known = try XCTUnwrap(RootIdentity.read(mount))
        try start(readRoot: { _ in known })
        let before = contents()
        try lose(.forced)
        emit(["a", "four"], id: 20)
        XCTAssertTrue(waitUntil { self.contents().records.count < before.records.count })
        XCTAssertLessThan(contents().net, 0)
    }

    func testAnotherDiskAtTheSamePathOnlyDiffersInItsUUID() throws {
        let first = try XCTUnwrap(RootIdentity.read(mount))
        XCTAssertNotNil(first.volumeUUID)
        try lose(.otherDisk)
        let second = try XCTUnwrap(RootIdentity.read(mount))
        XCTAssertNotEqual(first.volumeUUID, second.volumeUUID)
        XCTAssertEqual(RootIdentity.read("/nonexistent-root"), nil)
        try restore(.otherDisk)
    }

    func testRealDeletionsAreStillRecorded() throws {
        try start()
        try FileManager.default.removeItem(atPath: path("a"))
        try FileManager.default.removeItem(atPath: path("four"))
        emit(["a", "four"], id: 20)
        XCTAssertTrue(waitUntil { self.controller.withStore { $0.record(at: self.path("a/one")) == nil && $0.record(at: self.path("four")) == nil } })
        XCTAssertEqual(contents().totals, try fresh().totals(at: mount))
        XCTAssertLessThan(contents().net, 0)
        XCTAssertFalse(unavailable)
    }

    func testWholeVolumeFollowsFileEventsButHonorsDirectoryAndSubtreeHints() throws {
        let reads = OSAllocatedUnfairLock(initialState: [String]())
        try start(onListing: { path in reads.withLock { $0.append(path) } })
        reads.withLock { $0.removeAll() }
        let before = contents()
        try write("a/new", bytes: 300_000)
        try FileManager.default.moveItem(atPath: path("a/one"), toPath: path("b/c/moved"))
        try FileManager.default.removeItem(atPath: path("a/two"))
        func event(_ name: String, _ flags: Int, _ id: UInt64) -> FileSystemEvent {
            FileSystemEvent(path: path(name), flags: UInt32(flags), eventID: id)
        }
        controller.process([
            event("a/new", kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsFile, 11),
            event("a/one", kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemIsFile, 12),
            event("b/c/moved", kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemIsFile, 13),
            event("a/two", kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemIsFile, 14)
        ])
        XCTAssertEqual(reads.withLock { $0 }, [])
        let after = contents()
        XCTAssertEqual(after.cursor, 14)
        XCTAssertEqual(after.totals, try fresh().totals(at: mount))
        XCTAssertEqual(after.net - before.net, try XCTUnwrap(after.totals).allocatedSize - XCTUnwrap(before.totals).allocatedSize)
        XCTAssertNil(after.records[path("a/one")])
        XCTAssertNil(after.records[path("a/two")])
        XCTAssertEqual(after.records[path("b/c/moved")]?.identity, before.records[path("a/one")]?.identity)

        try write("a/unreported", bytes: 4096)
        controller.process([event("a", kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemModified, 15)])
        XCTAssertTrue(reads.withLock { $0 }.contains(path("a")))
        XCTAssertNotNil(contents().records[path("a/unreported")])
        try write("b/c/inner", bytes: 8192)
        controller.process([event("b", kFSEventStreamEventFlagMustScanSubDirs, 16)])
        XCTAssertNotNil(contents().records[path("b/c/inner")])
        XCTAssertEqual(contents().cursor, 16)
        XCTAssertEqual(contents().totals, try fresh().totals(at: mount))
    }

    func testFolderOnSameVolumeStillReconcilesUnreportedSiblings() throws {
        let root = path("a")
        let store = IndexStore(rootPath: root, records: try DirectoryScanner().scan(root: root).records)
        store.setLastEventID(10)
        try start(store: store)
        try FileManager.default.removeItem(atPath: path("a/one"))
        try write("a/created", bytes: 1024)
        controller.process([FileSystemEvent(path: path("a/created"),
            flags: UInt32(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsFile), eventID: 11)])
        controller.withStore {
            XCTAssertNil($0.record(at: path("a/one")))
            XCTAssertNotNil($0.record(at: path("a/created")))
            XCTAssertEqual($0.lastEventID, 11)
        }
    }

    func testWholeVolumeReplaysStructuralChangesFromSavedCursor() throws {
        let store = try fresh()
        store.setLastEventID(10)
        let old = try XCTUnwrap(store.totals(at: mount))
        let snapshots = SnapshotStore()
        let file = folder.appendingPathComponent("before.shidx")
        try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: "journal"), to: file)
        try write("b/c/new", bytes: 320_000)
        try FileManager.default.removeItem(atPath: path("a/one"))
        let reads = OSAllocatedUnfairLock(initialState: [String]())
        let saved = try snapshots.load(from: file)
        try start(store: snapshots.store(from: saved), onListing: { path in reads.withLock { $0.append(path) } },
                  replay: [
                    FileSystemEvent(path: path("b/c/new"), flags: UInt32(kFSEventStreamEventFlagItemCreated), eventID: 11),
                    FileSystemEvent(path: path("a/one"), flags: UInt32(kFSEventStreamEventFlagItemRemoved), eventID: 12)
                  ])
        XCTAssertEqual(stream?.since, 10)
        XCTAssertTrue(waitUntil { self.contents().cursor == 12 })
        XCTAssertFalse(reads.withLock { $0 }.contains(path("a")))
        XCTAssertFalse(reads.withLock { $0 }.contains(path("b/c")))
        let after = contents()
        XCTAssertEqual(after.totals, try fresh().totals(at: mount))
        XCTAssertEqual(after.net, try XCTUnwrap(after.totals).allocatedSize - old.allocatedSize)
        XCTAssertEqual(controller.currentStatus().recoveryCount, 0)
    }

    func testDeviceRegistrationUsesRelativeFolderWithoutDeliveryWrites() throws {
        let root = path("b/c")
        let identity = try XCTUnwrap(RootIdentity.read(root))
        let whole = try XCTUnwrap(DeviceEventScope.resolve(root: mount, identity: identity))
        let scope = try XCTUnwrap(DeviceEventScope.resolve(root: root, identity: identity))
        XCTAssertEqual(whole.relative, "")
        XCTAssertEqual(scope.relative, "b/c")
        XCTAssertEqual(scope.absolutePath("b/c/x"), root + "/x")
        XCTAssertEqual(scope.absolutePath(root + "/x"), root + "/x")
        XCTAssertEqual(scope.absolutePath("/"), mount)
        let probe = URL(fileURLWithPath: root + "/probe")
        let watcher = FSEventsWatcher(root: root, scope: scope, sinceWhen: UInt64(kFSEventStreamEventIdSinceNow),
                                      latency: 0.05) { _ in }
        XCTAssertFalse(watcher.checkDelivery(with: probe))
        controller = IndexController(rootPath: root, latency: 0.05)
        controller.requiredVolume = try XCTUnwrap(identity.volumeUUID)
        controller.deliveryFile = probe
        try controller.start()
        try write("a/sibling", bytes: 123)
        try write("b/c/new", bytes: 456)
        XCTAssertTrue(waitUntil {
            self.controller.withStore { $0.record(at: root + "/new")?.logicalSize == 456 }
        })
        XCTAssertFalse(FileManager.default.fileExists(atPath: probe.path))
        XCTAssertNil(controller.withStore { $0.record(at: path("a/sibling")) })
    }

    /// Exercise the native mount-path stream as well as the manual cursor tests.
    func testRealWholeVolumeChangesMatchAScanAcrossSiblingDirectories() throws {
        controller = IndexController(rootPath: mount, latency: 0.05)
        controller.requiredVolume = try XCTUnwrap(RootIdentity.read(mount)?.volumeUUID)
        try controller.start()
        func files(in store: IndexStore) -> [String: FileMetadata] {
            store.records.filter {
                $0.value.kind == .file && ($0.key.hasPrefix(path("a/")) || $0.key.hasPrefix(path("b/")))
            }
        }
        func settled(_ expected: [String: FileMetadata]) -> Bool {
            waitUntil {
                guard self.controller.currentStatus().eventQueueCaughtUp else { return false }
                return self.controller.withStore { files(in: $0) == expected }
            }
        }
        XCTAssertTrue(settled(files(in: try fresh())))
        for i in 0..<64 { try write("a/n\(i)", bytes: 4096 + i) }
        XCTAssertTrue(settled(files(in: try fresh())))
        for i in 0..<64 {
            if i.isMultiple(of: 2) {
                try FileManager.default.moveItem(atPath: path("a/n\(i)"), toPath: path("b/c/n\(i)"))
            } else {
                try FileManager.default.removeItem(atPath: path("a/n\(i)"))
            }
        }
        let expected = try fresh()
        XCTAssertTrue(settled(files(in: expected)))
        for subdirectory in ["a", "b/c"] {
            let directory = path(subdirectory)
            XCTAssertEqual(controller.withStore { $0.totals(at: directory) }, expected.totals(at: directory))
        }
    }

    private func startOnFolder(scanner: DirectoryScanner = DirectoryScanner(), readRoot: ((String) -> RootIdentity?)? = nil) throws -> String {
        let root = folder.path + "/plain"
        try? FileManager.default.removeItem(atPath: root)
        for name in ["sub", "locked"] { try FileManager.default.createDirectory(atPath: root + "/" + name, withIntermediateDirectories: true) }
        for name in ["kept", "deleted", "sub/inner", "locked/inner"] {
            try Data(repeating: 7, count: 50_000).write(to: URL(fileURLWithPath: root + "/" + name))
        }
        let store = IndexStore(rootPath: root, records: try DirectoryScanner().scan(root: root).records)
        store.setLastEventID(10)
        controller = IndexController(rootPath: root, store: store, savedFSEventsUUID: "journal", scanner: scanner,
            snapshotStore: SnapshotStore(), excludedPaths: [], latency: 0.01, diagnostics: nil, eventClock: { 10 },
            watcherFactory: { [unowned self] _, since, _, handler in
                let stream = ManualStream(since: since, handler: handler)
                self.stream = stream
                return stream
            })
        controller.readJournalID = { _ in "journal" }
        controller.rootCheckInterval = 0.05
        if let readRoot { controller.readRoot = readRoot }
        activity = SpaceActivity(root: root)
        controller.observeActivity(activity)
        try controller.start()
        XCTAssertTrue(waitUntil { self.controller.currentStatus().eventQueueCaughtUp })
        return root
    }

    private func send(_ paths: [String], _ flags: Int, _ id: UInt64) {
        stream?.handler(paths.map { FileSystemEvent(path: $0, flags: UInt32(flags), eventID: id) })
    }

    /// An ordinary folder that is moved away as a whole counts as unavailable,
    /// while the deletion of what it contains is recorded.
    func testFolderMovedAwayKeepsItsIndexAndLeavesAGap() throws {
        let root = try startOnFolder(), away = folder.path + "/away"
        try FileManager.default.removeItem(atPath: root + "/deleted")
        send([root + "/deleted"], kFSEventStreamEventFlagItemRemoved, 20)
        XCTAssertTrue(waitUntil { self.controller.withStore { $0.record(at: root + "/deleted") == nil } })
        let before = controller.withStore { $0.records }
        let net = activity.report(directory: root, interval: 3600).net
        XCTAssertLessThan(net, 0)
        XCTAssertFalse(activity.report(directory: root, interval: 3600).gap)

        try FileManager.default.moveItem(atPath: root, toPath: away)
        send([root + "/kept", root + "/sub"], kFSEventStreamEventFlagItemRemoved, 21)
        send([root], kFSEventStreamEventFlagRootChanged, 22)
        XCTAssertTrue(waitUntil { self.unavailable })
        XCTAssertEqual(controller.withStore { $0.records }, before)

        try FileManager.default.moveItem(atPath: away, toPath: root)
        XCTAssertTrue(waitUntil { !self.unavailable && self.controller.currentStatus().eventQueueCaughtUp })
        XCTAssertEqual(controller.withStore { $0.records }, before)
        let after = activity.report(directory: root, interval: 3600)
        XCTAssertTrue(after.gap)
        XCTAssertEqual(after.net, net)
        // The interruption ends with the return.
        XCTAssertFalse(activity.report(directory: root, interval: 60, now: Date().addingTimeInterval(120)).gap)
    }

    /// Disks have system folders that nobody may read.
    func testInterruptionEndsBesideAnUnreadableFolder() throws {
        let root = try startOnFolder(), away = folder.path + "/away"
        controller.permissionRetryDelay = 0.1
        chmod(root + "/locked", 0)
        defer { chmod(root + "/locked", 0o755) }
        send([root + "/locked"], kFSEventStreamEventFlagMustScanSubDirs, 20)
        XCTAssertTrue(waitUntil { !self.controller.coverageIssues().isEmpty })
        Thread.sleep(forTimeInterval: 0.2)
        try FileManager.default.moveItem(atPath: root, toPath: away)
        send([root], kFSEventStreamEventFlagRootChanged, 21)
        XCTAssertTrue(waitUntil { self.unavailable })
        try FileManager.default.moveItem(atPath: away, toPath: root)
        XCTAssertTrue(waitUntil { !self.unavailable && self.controller.currentStatus().eventQueueCaughtUp })
        XCTAssertTrue(waitUntil(timeout: 3) {
            !self.activity.report(directory: root, interval: 60, now: Date().addingTimeInterval(120)).gap
        })
        XCTAssertTrue(activity.report(directory: root, interval: 3600).gap)
    }

    func testCursorStaysBeforeAFailedReadOfALostRoot() throws {
        for check in 1...8 {
            let state = OSAllocatedUnfairLock(initialState: (armed: false, calls: 0))
            let root = try startOnFolder(readRoot: { path in
                let gone = state.withLock { state in
                    if state.armed { state.calls += 1 }
                    return state.armed && state.calls >= check
                }
                return gone ? nil : RootIdentity.read(path)
            })
            chmod(root + "/locked", 0)
            defer { chmod(root + "/locked", 0o755) }
            state.withLock { $0.armed = true }
            send([root + "/locked"], kFSEventStreamEventFlagMustScanSubDirs, 20)
            _ = waitUntil(timeout: 1) { self.unavailable }
            XCTAssertFalse(controller.withStore { $0.lastEventID } == 20 && controller.coverageIssues().isEmpty, "check \(check)")
            controller.stop()
        }
    }

    func testConfirmedChangesAreSavedWhileTheRootIsGone() throws {
        let state = OSAllocatedUnfairLock(initialState: (armed: false, gone: false))
        var scanner = DirectoryScanner()
        scanner.scanStartedObserver = {
            guard state.withLock({ $0.armed }) else { return }
            Thread.sleep(forTimeInterval: 0.6)
            state.withLock { $0.gone = true }
        }
        let root = try startOnFolder(scanner: scanner, readRoot: { path in state.withLock { $0.gone } ? nil : RootIdentity.read(path) })
        controller.configurePersistence(at: folder.appendingPathComponent("saved.shidx"), options: PersistenceOptions(interval: 0.2))
        XCTAssertTrue(waitUntil { self.controller.currentStatus().completedSaveCount > 0 && !self.controller.currentStatus().isSaving })
        try FileManager.default.removeItem(atPath: root + "/deleted")
        state.withLock { $0.armed = true }
        send([root + "/deleted"], kFSEventStreamEventFlagItemRemoved, 20)
        send([root + "/sub"], kFSEventStreamEventFlagMustScanSubDirs, 21)
        XCTAssertTrue(waitUntil { self.unavailable })
        XCTAssertNil(controller.withStore { $0.record(at: root + "/deleted") })
        XCTAssertTrue(waitUntil(timeout: 10) { self.controller.savedRevision() == self.controller.withStore { $0.revision } })
    }

    func testEachEjectRequestStartsTheWaitAgain() throws {
        _ = try startOnFolder()
        let first = stream
        XCTAssertTrue(controller.prepareForUnmount(resumeAfter: 1))
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertTrue(controller.prepareForUnmount(resumeAfter: 1))
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertTrue(stream === first)
        XCTAssertTrue(waitUntil { self.stream !== first })
    }

    func testEjectRequestDoesNotWaitForABusyIndex() throws {
        _ = try startOnFolder()
        let held = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let controller = controller!
        Thread.detachNewThread { controller.withStore { _ in held.signal(); release.wait() } }
        held.wait()
        let started = Date()
        XCTAssertFalse(controller.prepareForUnmount(timeout: 0.2, resumeAfter: 0.1))
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        release.signal()
    }

    func testEjectRequestEndsTheObservationOfTheShownFolder() throws {
        let root = try startOnFolder()
        controller.setBrowsedDirectory(root + "/sub") { _ in }
        XCTAssertTrue(waitUntil { self.controller.isBrowsing })
        XCTAssertTrue(controller.prepareForUnmount(resumeAfter: 60))
        XCTAssertFalse(controller.isBrowsing)
        controller.setBrowsedDirectory(root + "/sub") { _ in }
        XCTAssertFalse(controller.isBrowsing)
    }

    func testReturningDiskIsReadAgain() throws {
        try start()
        let device = try XCTUnwrap(RootIdentity.read(mount)).directory.deviceID
        try lose(.folderRemoved)
        emitTrailingEvents()
        XCTAssertTrue(waitUntil { self.unavailable })
        controller.readJournalID = { _ in "another journal" }
        let elsewhere = folder.path + "/elsewhere"
        try disk.attach(at: elsewhere)
        try Data(repeating: 7, count: 100_000).write(to: URL(fileURLWithPath: elsewhere + "/while-away"))
        try disk.detach(at: elsewhere)
        try disk.attach()
        if RootIdentity.read(mount)?.directory.deviceID != device {
            XCTAssertTrue(waitUntil { self.controller.currentStatus().needsReopening })
            try reopen(journal: "another journal")
        }
        XCTAssertTrue(waitUntil { self.controller.currentStatus().eventQueueCaughtUp && !self.unavailable })
        XCTAssertEqual(contents().totals, try fresh().totals(at: mount))
    }

    /// What the owner of the index does when the disk has another device number.
    private func reopen(journal: String) throws {
        let file = folder.appendingPathComponent("reopened.shidx")
        try controller.saveSnapshot(to: file)
        controller.stop()
        let snapshots = SnapshotStore()
        let opened = try XCTUnwrap(snapshots.relocating(snapshots.open(file, expectedRoot: mount), to: mount, at: file))
        try start(journal: journal, store: snapshots.restore(opened).store)
    }

    func testIndexFollowsTheDiskToAnotherDeviceNumber() throws {
        try start()
        let file = folder.appendingPathComponent("saved.shidx")
        controller.configurePersistence(at: file, options: PersistenceOptions(interval: 0.05))
        XCTAssertTrue(waitUntil { self.controller.currentStatus().completedSaveCount > 0 })
        try write("a/later", bytes: 50_000)
        try FileManager.default.removeItem(atPath: path("a/two"))
        emit(["a/later", "a/two"], id: 20)
        XCTAssertTrue(waitUntil { self.contents().records[self.path("a/later")] != nil && self.contents().records[self.path("a/two")] == nil })
        XCTAssertTrue(waitUntil { self.controller.savedRevision() == self.controller.withStore { $0.revision } })
        controller.stop()
        let device = try XCTUnwrap(RootIdentity.read(mount)).directory.deviceID
        let elsewhere = folder.path + "/elsewhere"
        let other = try secondDisk()
        defer { try? other.detachIfNeeded() }
        for attempt in 0..<10 where RootIdentity.read(mount)?.directory.deviceID == device {
            // Device numbers are reused, also by disks of other tests.
            try disk.detach()
            if attempt.isMultiple(of: 2) { try other.attach(at: elsewhere) } else { try other.detach(at: elsewhere) }
            try disk.attach()
        }
        XCTAssertNotEqual(RootIdentity.read(mount)?.directory.deviceID, device)

        let snapshots = SnapshotStore()
        let saved = try Data(contentsOf: file)
        chmod(folder.path, 0o500)
        XCTAssertThrowsError(try snapshots.relocating(snapshots.open(file, expectedRoot: mount), to: mount, at: file))
        chmod(folder.path, 0o700)
        XCTAssertEqual(try Data(contentsOf: file), saved)

        let before = try snapshots.load(from: file, expectedRoot: mount)
        let opened = try XCTUnwrap(snapshots.relocating(snapshots.open(file, expectedRoot: mount), to: mount, at: file))
        let after = snapshots.restore(opened)
        XCTAssertEqual(after.checkpointID, before.checkpointID)
        XCTAssertEqual(after.lastEventID, before.lastEventID)
        let expected = try fresh()
        XCTAssertEqual(after.store.records.count, expected.records.count)
        for (path, record) in expected.records where path != mount {
            XCTAssertTrue(after.store.records[path]?.isSemanticallyEqual(to: record) == true, path)
        }
        XCTAssertEqual(after.store.totals(at: mount), expected.totals(at: mount))
        XCTAssertNil(try snapshots.relocating(snapshots.open(file, expectedRoot: mount), to: mount, at: file))

        let scans = OSAllocatedUnfairLock(initialState: 0)
        scanStarted.arm { scans.withLock { $0 += 1 } }
        try start(store: after.store)
        emit(["a/one"], flags: kFSEventStreamEventFlagItemModified, id: 30)
        XCTAssertTrue(waitUntil { self.contents().cursor == 30 })
        XCTAssertEqual(scans.withLock { $0 }, 0)
        XCTAssertEqual(contents().net, 0)
        XCTAssertEqual(contents().totals, expected.totals(at: mount))
    }

    func testRefusedEjectResumesFromTheCursor() throws {
        try start()
        let before = contents()
        scanStarted.arm { Thread.sleep(forTimeInterval: 0.2) }
        emit([""], flags: kFSEventStreamEventFlagMustScanSubDirs, id: 20)
        XCTAssertTrue(controller.prepareForUnmount(resumeAfter: 0.3))
        emit(["four"], id: 21)
        XCTAssertEqual(contents(), before)
        XCTAssertFalse(unavailable)
        XCTAssertTrue(waitUntil { self.controller.currentStatus().eventQueueCaughtUp })
        XCTAssertEqual(stream?.since, before.cursor)
        XCTAssertEqual(contents().totals, before.totals)
        try write("later", bytes: 100_000)
        emit(["later"], flags: kFSEventStreamEventFlagItemCreated, id: 22)
        XCTAssertTrue(waitUntil { self.contents().records[self.path("later")] != nil })
    }

    /// A normal eject fails while a file or directory of the disk is open.
    func testEjectSucceedsDuringAScan() throws {
        try start()
        let before = contents()
        let reading = DispatchSemaphore(value: 0)
        scanStarted.arm { reading.signal(); Thread.sleep(forTimeInterval: 0.2) }
        emit([""], flags: kFSEventStreamEventFlagMustScanSubDirs, id: 20)
        reading.wait()
        XCTAssertTrue(controller.prepareForUnmount(resumeAfter: 1))
        try disk.detach(force: false)
        // The check can run before a slow eject has finished. Then the events of the lost root tell.
        XCTAssertTrue(waitUntil { self.emitTrailingEvents(); return self.unavailable })
        XCTAssertEqual(contents(), before.interrupted)
        try disk.attach()
    }
}
