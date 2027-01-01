import Foundation
import XCTest
@testable import SpaceHelperCore
@testable import SpaceHelperEngine

final class MonitoringSessionTests: XCTestCase {
    private func fixture(_ run: (String, MonitoringFiles) throws -> Void) throws {
        let base = URL(fileURLWithPath: "/private/tmp/session-\(UUID())")
        let root = base.appendingPathComponent("input")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try Data(repeating: 1, count: 8192).write(to: root.appendingPathComponent("seed"))
        try run(root.path, MonitoringFiles(snapshot: base.appendingPathComponent("state/location.shidx")))
    }

    private func make(_ root: String, _ files: MonitoringFiles,
                      writer: ChangeHistoryStore.Writer = .init()) -> MonitoringSession {
        let configured: Set<String> = [root + "/ignored"]
        return try! MonitoringSession(root: root, files: files, activity: SpaceActivity(root: root), writer: writer,
                                 exclusions: files.exclusions(root: root, configured: configured, recorder: nil),
                                 scopeExclusions: configured)
    }

    func testSkipAndUndoRetainVerifiedHistoryAcrossWriterRestarts() throws {
        try fixture { root, files in
            let seed = root + "/seed"
            func session(_ paths: Set<String>) throws -> MonitoringSession {
                try MonitoringSession(root: root, files: files, activity: SpaceActivity(root: root), writer: .init(),
                    exclusions: files.exclusions(root: root, configured: paths, recorder: nil), scopeExclusions: paths)
            }
            let first = try session([])
            try first.start()
            first.activity.record([root + "/kept": 512], source: .live)
            try first.close()
            for paths: Set<String> in [[seed], []] {
                let next = try session(paths)
                try next.start()
                for _ in 0..<500 where !next.controller.currentStatus().eventQueueCaughtUp {
                    Thread.sleep(forTimeInterval: 0.01)
                }
                XCTAssertTrue(next.controller.currentStatus().eventQueueCaughtUp)
                XCTAssertEqual(next.controller.withStore { $0.record(at: seed) != nil }, paths.isEmpty)
                let report = next.activity.report(directory: root, interval: 3600, now: Date() + 1)
                XCTAssertEqual(report.net, 512, "A scope change is not a physical file change")
                XCTAssertTrue(report.gap)
                try next.close()
            }
            let stopped = try files.readStopped(root: root, stoppedAt: nil, retentionDays: 7, scopeExclusions: [])
            XCTAssertEqual(stopped.activity.report(directory: root, interval: 3600, now: Date() + 2).net, 512)
        }
    }

    func testSingleStartConcurrentStopAndHandoff() throws {
        try fixture { root, files in
            let owner = make(root, files)
            try owner.start()
            XCTAssertThrowsError(try owner.start())
            XCTAssertTrue(owner.controller.currentStatus().isWatching)
            let stale = owner.historyCheckpoint()
            DispatchQueue.concurrentPerform(iterations: 4) { _ in
                do { try owner.close(keepingIndex: true, stoppedAt: Date()) }
                catch { XCTFail("Failed to drain: \(error)") }
            }
            XCTAssertFalse(owner.controller.currentStatus().isWatching)
            XCTAssertThrowsError(try owner.start())
            let saved = try SnapshotStore().load(from: files.snapshot, expectedRoot: root)
            let data = try Data(contentsOf: files.history)
            try owner.close()
            let reader = try files.readStopped(root: root, stoppedAt: nil, retentionDays: 7,
                                               scopeExclusions: [root + "/ignored"])
            XCTAssertFalse(reader.controller.currentStatus().isWatching)
            XCTAssertEqual(reader.controller.withStore { $0.recordCount }, 2)
            XCTAssertEqual(try Data(contentsOf: files.history), data)
            let next = make(root, files)
            XCTAssertTrue(next.restoredIndex)
            XCTAssertEqual(next.restoration, .anchored)
            XCTAssertEqual(next.controller.withStore { $0.lastEventID }, saved.lastEventID)
            XCTAssertEqual(next.controller.withStore { $0.recordCount }, 2)
            try next.start()
            XCTAssertThrowsError(try stale.save(periodic: true))
            XCTAssertTrue(next.controller.currentStatus().isWatching)
            try next.close()
            XCTAssertFalse(next.controller.currentStatus().isWatching)
        }
    }

    func testASavedIndexIsReadableBeforeItsHistoryIsRestored() throws {
        try fixture { root, files in
            func open(_ activity: SpaceActivity, _ onOpened: (IndexController) -> Void) -> MonitoringSession {
                try! MonitoringSession(root: root, files: files, activity: activity, writer: .init(),
                                  exclusions: files.exclusions(root: root, configured: [], recorder: nil),
                                  scopeExclusions: [], onOpened: onOpened)
            }
            let first = open(SpaceActivity(root: root)) { _ in XCTFail("There is no index to show") }
            XCTAssertFalse(first.restoredIndex)
            try first.start()
            try first.close()

            let activity = SpaceActivity(root: root)
            let fresh = activity.trendHistoryStart()
            var records = 0, shown: IndexController?
            let next = open(activity) { controller in
                shown = controller
                records = controller.withPresentationStore { $0.recordCount }
                XCTAssertEqual(activity.trendHistoryStart(), fresh, "The history was restored first")
            }
            XCTAssertEqual(records, 2)
            XCTAssertTrue(shown === next.controller)
            XCTAssertNotNil(next.restoration)
            try next.close()
        }
    }

    func testCancelBeforeRegistrationDoesNotPublishAnEmptyCheckpoint() throws {
        try fixture { root, files in
            let session = make(root, files)
            try session.close()
            XCTAssertThrowsError(try session.start())
            XCTAssertFalse(session.controller.currentStatus().isWatching)
            XCTAssertFalse(FileManager.default.fileExists(atPath: files.snapshot.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: files.history.path))
        }
    }

    func testClearRejectsQueuedCheckpointAcrossRetentionChange() throws {
        try fixture { root, files in
            let writer = ChangeHistoryStore.Writer()
            let session = make(root, files, writer: writer)
            try session.start()
            XCTAssertEqual(session.controller.deliveryFile, files.delivery)
            XCTAssertTrue(FileManager.default.fileExists(atPath: files.delivery.deletingLastPathComponent().path))
            try session.historyCheckpoint().save()
            let queued = session.historyCheckpoint()
            session.activity.setRetention(days: 2)
            let now = Date()
            session.clearHistory(now: now)
            try queued.save(periodic: true)
            XCTAssertNil(ChangeHistoryStore.load(from: files.history))
            try session.close()
            let restored = make(root, files)
            XCTAssertEqual(restored.restoration, .anchored)
            XCTAssertEqual(restored.activity.report(directory: root, interval: 604_800).net, 0)
            try restored.close()
        }
    }

    func testLegacyScopeAndDamagedManifestArePreserved() throws {
        try fixture { root, files in
            let now = Date()
            let legacy = StoredChangeHistory(rootSamples: [
                ChangeSample(date: now - 20, allocatedSize: 0, directories: [:]),
                ChangeSample(date: now - 10, allocatedSize: 4096, directories: [:])
            ])
            try ChangeHistoryStore.saveSync(legacy, to: files.legacy)
            let owner = make(root, files)
            XCTAssertEqual(owner.activity.report(directory: root, interval: 86400, now: now + 1).net, 4096)
            try owner.start()
            try owner.close()
            let original = Data("invalid manifest".utf8)
            try original.write(to: files.history)
            let recovery = make(root, files)
            XCTAssertNil(recovery.restoration)
            try recovery.start()
            try recovery.close()
            XCTAssertEqual(try Data(contentsOf: files.history), original)
            XCTAssertTrue(FileManager.default.fileExists(atPath: ChangeHistoryStore.recoveryURL(for: files.history).path))
        }
    }

    func testDashboardPhaseAndBoundedStartup() {
        XCTAssertFalse(MonitoringPhase.idle.isMonitoring)
        XCTAssertTrue(MonitoringPhase.starting.isMonitoring)
        XCTAssertTrue(MonitoringPhase.running.isMonitoring)
        XCTAssertFalse(MonitoringPhase.stopping.isMonitoring)
        XCTAssertFalse(MonitoringPhase.terminating.isMonitoring)
        XCTAssertEqual((0...4).map { MonitoringPhase.startupSlots(inUse: $0) }, [2, 1, 0, 0, 0])
    }
}

extension MonitoringSessionTests {
    func testExistingCheckpointIsReadableWithoutSubscribing() throws {
        func verify(_ files: MonitoringFiles) throws {
            let snapshot = try SnapshotStore().load(from: files.snapshot)
            let history = try XCTUnwrap(ChangeHistoryStore.load(from: files.history)?.activity)
            let exclusions = Set(history.scope.dropFirst())
            let activity = SpaceActivity(root: snapshot.rootPath, now: history.saved)
            let reader = try MonitoringSession(root: snapshot.rootPath, files: files, activity: activity,
                writer: .init(), exclusions: files.exclusions(root: snapshot.rootPath, configured: exclusions, recorder: nil),
                scopeExclusions: exclusions)
            XCTAssertTrue(reader.restoredIndex)
            XCTAssertTrue(reader.restoration == .anchored || reader.restoration == .exact)
            XCTAssertFalse(reader.controller.currentStatus().isWatching)
            let index = SnapshotStore().store(from: snapshot)
            XCTAssertEqual(reader.controller.withStore { $0.lastEventID }, snapshot.lastEventID)
            XCTAssertEqual(reader.controller.withStore { $0.recordCount }, index.recordCount)
            XCTAssertEqual(reader.controller.withStore { $0.totals(at: snapshot.rootPath) }, index.totals(at: snapshot.rootPath))
            let frozen = try files.readStopped(root: snapshot.rootPath, stoppedAt: history.saved,
                                               retentionDays: 7, scopeExclusions: exclusions)
            XCTAssertFalse(frozen.controller.currentStatus().isWatching)
            for span: TimeInterval in [60, 3600, 86400] {
                let normal = reader.activity.report(directory: snapshot.rootPath, interval: span, now: history.saved)
                let stopped = frozen.activity.report(directory: snapshot.rootPath, interval: span, now: history.saved)
                XCTAssertEqual(normal.net, stopped.net)
                XCTAssertTrue(normal.children == stopped.children)
            }
            try reader.close()
            print("SESSION_COMPAT records=\(index.recordCount) restoration=\(reader.restoration?.rawValue ?? "none")")
        }

        if let copy = ProcessInfo.processInfo.environment["SPACE_HELPER_SESSION_COPY"] {
            try verify(MonitoringFiles(snapshot: URL(fileURLWithPath: copy)))
        } else {
            // Produce a checkpoint using the pre-session controller API.
            try fixture { root, files in
                let controller = IndexController(rootPath: root)
                let activity = SpaceActivity(root: root)
                let writer = ChangeHistoryStore.Writer()
                let scope = [FSEventsWatcher.volumeUUID(for: root) ?? "unknown", root + "/ignored"]
                controller.observeActivity(activity, indexSavedAt: nil, checkpointID: nil, baseCheckpointID: nil,
                    persistence: ChangeHistoryStore.IndexHistory(url: files.history, writer: writer, scope: scope, volume: nil))
                try controller.start()
                controller.configurePersistence(at: files.snapshot)
                try controller.stopForTermination()
                try verify(files)
            }
        }
    }

    func testStartAndCloseRaceCannotLeaveWatcherRunning() throws {
        try fixture { root, files in
            for _ in 0..<8 {
                let owner = make(root, files)
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global().async {
                    defer { group.leave() }
                    // A close may cancel registration or the initial scan.
                    try? owner.start()
                }
                try owner.close()
                XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
                XCTAssertFalse(owner.controller.currentStatus().isWatching)
                XCTAssertThrowsError(try owner.start())
            }
        }
    }
}

extension MonitoringSessionTests {
    func testAutomaticCalibrationWaitsForReplayAndKeepsPartialRetry() throws {
        try fixture { root, files in
            let session = make(root, files)
            try session.start()
            defer { try? session.close() }
            var status = session.controller.currentStatus()
            let now = Date()
            var journal = CalibrationJournal()
            status.isWaitingForStartupHistory = true
            XCTAssertFalse(status.readyForAutomaticCalibration)
            XCTAssertFalse(journal.restoreBaseline(status: status, allocated: 8192, interval: 86_400, now: now))
            status.isWaitingForStartupHistory = false
            status.isRebuilding = true
            XCTAssertFalse(status.readyForAutomaticCalibration)
            status.isRebuilding = false
            status.hasIncompleteSubtrees = true
            XCTAssertTrue(journal.restoreBaseline(status: status, allocated: nil, interval: 86_400, now: now))
            XCTAssertNil(journal.lastFullCalibrationDate)
            XCTAssertEqual(journal.nextFullCalibrationDate, now + 86_400)
            status.hasIncompleteSubtrees = false
            XCTAssertFalse(journal.restoreBaseline(status: status, allocated: 8192, interval: 86_400, now: now + 60))
            XCTAssertFalse(journal.fullDue(at: now + 60, interval: 86_400))
            let record = try XCTUnwrap(session.controller.withStore { $0.record(at: root) })
            let result = CalibrationResult(status: status, installed: true, calibration: (8192, record), deviation: 0, error: nil)
            XCTAssertTrue(journal.apply(result, scope: .full, baseDays: 1))
            XCTAssertNotNil(journal.lastFullCalibrationDate)
            XCTAssertFalse(journal.shouldCheckLocal(at: now + 899, lastCheck: now))
            XCTAssertTrue(journal.shouldCheckLocal(at: now + 900, lastCheck: now))
        }
    }
}

extension MonitoringSessionTests {
    func testStoppedReaderRestoresCoverageWithoutOwningOrClearingPendingMarker() throws {
        try fixture { root, files in
            let scanner = DirectoryScanner()
            let store = IndexStore(rootPath: root, records: try scanner.scan(root: root).records, lastEventID: 15)
            store.coverage.retryPaths[root + "/inaccessible"] = EPERM
            let snapshots = SnapshotStore()
            try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: "fixture"), to: files.snapshot)
            let original = try Data(contentsOf: files.snapshot)
            let end = Date(timeIntervalSince1970: 1_800_000_000)
            let marker = try JSONEncoder().encode(MonitoringGap(start: end - 60, end: end))
            try marker.write(to: files.verification)
            for _ in 0..<2 {
                let frozen = try files.readStopped(root: root, stoppedAt: end, retentionDays: 7, scopeExclusions: [])
                let status = frozen.controller.currentStatus()
                XCTAssertFalse(status.isWatching)
                XCTAssertEqual(status.pendingVerificationSince, end)
                XCTAssertTrue(status.hasIncompleteSubtrees)
                XCTAssertEqual(status.issueCounts[EPERM], 1)
                frozen.controller.verifiedFullPass(started: end + 1, revision: 0)
                XCTAssertEqual(try Data(contentsOf: files.verification), marker)
                XCTAssertEqual(try Data(contentsOf: files.snapshot), original)
                XCTAssertFalse(FileManager.default.fileExists(atPath: files.history.path))
            }
            try FileManager.default.removeItem(at: files.verification)
            let cleared = try files.readStopped(root: root, stoppedAt: end, retentionDays: 7, scopeExclusions: [])
            XCTAssertNil(cleared.controller.currentStatus().pendingVerificationSince)
        }
    }
}

extension MonitoringSessionTests {
    func testStagingCleanupSkipsLiveYoungLinkedForeignAndOtherDatasetFiles() throws {
        try fixture { _, files in
            let manager = FileManager.default
            let folder = files.snapshot.deletingLastPathComponent()
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            let id = UUID(), now = Date()
            func stage(_ name: String, age: Double = 90_000) throws -> URL {
                let url = folder.appendingPathComponent(name)
                try Data("safe".utf8).write(to: url)
                try manager.setAttributes([.modificationDate: now - age], ofItemAtPath: url.path)
                return url
            }
            func name(_ id: UUID, delta: Bool = false) -> String {
                ".\(id.uuidString).shidx" + (delta ? ".delta" : "") + ".\(UUID().uuidString).tmp"
            }
            let stale = try stage(name(id)), delta = try stage(name(id, delta: true))
            let other = try stage(name(UUID())), fresh = try stage(name(id), age: 100)
            let kept = try stage(".\(id.uuidString).shidx.not-a-uuid.tmp")
            let busy = try stage(name(id))
            let fd = open(busy.path, O_RDWR | O_EXLOCK | O_NONBLOCK)
            XCTAssertGreaterThanOrEqual(fd, 0)
            defer { close(fd) }
            let linked = folder.appendingPathComponent(name(id))
            try manager.createSymbolicLink(at: linked, withDestinationURL: kept)
            let hard = try stage(name(id))
            try manager.linkItem(at: hard, to: folder.appendingPathComponent("other-name"))
            let count = MonitoringFiles.reapStaging(in: folder, datasets: [id], before: now - 86_400)
            XCTAssertEqual(count, 2)
            for url in [stale, delta] { XCTAssertFalse(manager.fileExists(atPath: url.path)) }
            for url in [other, fresh, kept, busy, linked, hard] { XCTAssertEqual(try Data(contentsOf: url), Data("safe".utf8)) }
        }
    }

    func testInventoryIncludesOrphanRecoverySegmentsAndRemovalCanRetry() throws {
        try fixture { _, files in
            let manager = FileManager.default
            let recovery = ChangeHistoryStore.recoveryURL(for: files.history)
            let alternate = recovery.appendingPathComponent("4.activity.json")
            let parts = ChangeHistoryStore.segmentURL(for: alternate)
            try manager.createDirectory(at: parts, withIntermediateDirectories: true)
            let segment = parts.appendingPathComponent("space-v2-" + String(repeating: "a", count: 64) + ".shb")
            let unrelated = parts.appendingPathComponent("personal.shb")
            let kept = recovery.appendingPathComponent("draft.activity.json")
            let current = ChangeHistoryStore.recentURL(for: files.history)
            let orphan = ChangeHistoryStore.recentURL(for: recovery.appendingPathComponent("7.activity.json"))
            for url in [segment, unrelated, kept, files.history, current, orphan, files.snapshot, files.verification] {
                try Data("size".utf8).write(to: url)
            }
            XCTAssertEqual(try files.storedBytes(), 24)
            let unsafe = ChangeHistoryStore.segmentURL(for: files.history)
            try manager.createSymbolicLink(at: unsafe, withDestinationURL: parts)
            XCTAssertThrowsError(try files.storedBytes())
            XCTAssertThrowsError(try files.removeStoredData())
            XCTAssertTrue(manager.fileExists(atPath: segment.path))
            try manager.removeItem(at: unsafe)
            try files.removeStoredData()
            try files.removeStoredData()
            XCTAssertEqual(try files.storedBytes(), 0)
            for url in [segment, files.history, current, orphan, files.snapshot, files.verification] {
                XCTAssertFalse(manager.fileExists(atPath: url.path))
            }
            for url in [unrelated, kept] { XCTAssertEqual(try Data(contentsOf: url), Data("size".utf8)) }
        }
    }
}
