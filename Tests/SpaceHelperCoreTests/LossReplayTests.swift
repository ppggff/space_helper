import CoreServices
import os
import XCTest
@testable import SpaceHelperCore

private let dropped = UInt32(kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagMustScanSubDirs)
private let historyDone = UInt32(kFSEventStreamEventFlagHistoryDone)
private let created = UInt32(kFSEventStreamEventFlagItemCreated)
private let sinceNow = UInt64(kFSEventStreamEventIdSinceNow)

private final class ScriptedWatcher: FileSystemWatching {
    let since: UInt64
    let handler: ([FileSystemEvent]) -> Void
    private(set) var stopped = false
    private(set) var checked: URL?
    var starts = true
    init(since: UInt64, handler: @escaping ([FileSystemEvent]) -> Void) {
        self.since = since
        self.handler = handler
    }
    func start() -> Bool { starts }
    func stop() { stopped = true }
    func flushPendingEvents() {}
    func checkDelivery(with file: URL) -> Bool {
        checked = file
        return true
    }
    var latestEventID: UInt64 { since }
}

private final class Streams: @unchecked Sendable {
    private let lock = NSLock()
    private var made = [ScriptedWatcher]()
    var archive: UInt64 = 1_000
    private var reads = 0
    var archiveReads: Int { lock.withLock { reads } }
    func readArchive() -> UInt64 { lock.withLock { reads += 1; return archive } }
    var clock: UInt64 = 10
    var readersStart = true
    var live: [ScriptedWatcher] { lock.withLock { made.filter { $0.since == sinceNow } } }
    var readers: [ScriptedWatcher] { lock.withLock { made.filter { $0.since != sinceNow } } }
    func make(_ since: UInt64, _ handler: @escaping ([FileSystemEvent]) -> Void) -> FileSystemWatching {
        let watcher = ScriptedWatcher(since: since, handler: handler)
        if since != sinceNow { watcher.starts = readersStart }
        lock.withLock { made.append(watcher) }
        return watcher
    }
}

final class LossReplayTests: XCTestCase {
    func testExtremeReplayCannotWrapOrCertifyAPurgedJournal() {
        let eventID = UInt64.max - 7
        var replay = LossReplay(from: .max - 100, journal: "j", policy: policy, now: 0, deferred: true)
        replay.settle(at: .max - 2)
        let update = event(root, eventID)
        let first = replay.receive([update], now: 1)
        XCTAssertEqual(first.events, [update])
        XCTAssertEqual(first.outcome, .reading)
        XCTAssertEqual(replay.receive([], now: 2).outcome, .reading)
        XCTAssertEqual(replay.receive([done(.max - 2)], now: 3).outcome, .complete)

        var purged = LossReplay(from: 10, journal: "j", policy: policy, now: 0, deferred: true)
        purged.settle(at: 100)
        let invalid = event(root, 100, historyDone | UInt32(kFSEventStreamEventFlagMustScanSubDirs))
        let result = purged.receive([event(root, 45), invalid])
        XCTAssertEqual(result.outcome, .unusable)
        XCTAssertTrue(result.events.isEmpty)
    }

    func testExtremeBackwardClockAndBoundedGapsSurviveReopening() throws {
        let time = Date(timeIntervalSince1970: 1_700_000_000)
        var marker = PendingVerification(previous: nil, since: time + 100, until: time + 200)
        marker = PendingVerification(previous: marker, since: time + 120, until: time + 150)
        XCTAssertEqual(marker.end, time + 200)
        marker = PendingVerification(previous: marker, since: time + 50, until: time + 40)
        XCTAssertEqual(marker.gaps.map { $0.start..<$0.end }, [(time + 40)..<(time + 50), (time + 100)..<(time + 200)])
        var intervals = marker.gaps
        for i in 1...500 {
            let start = time + Double(300 + 4 * i)
            let end = start + 1
            marker = PendingVerification(previous: marker, since: start, until: end)
            intervals.append(MonitoringGap(start: start, end: end))
        }
        let path = outside.appendingPathComponent("bounded.pending")
        try JSONEncoder().encode(marker).write(to: path, options: .atomic)
        let restored = try pending(path)
        XCTAssertEqual(restored.gaps.count, 32)
        XCTAssertTrue(intervals.allSatisfy { original in
            restored.gaps.contains { $0.start <= original.start && $0.end >= original.end }
        })
    }

    func testExtremeFullDayOfPressureExpiresOnceAndPreservesLiveAccounting() throws {
        try makeDirectories(2)
        let streams = Streams(), budget = WorkBudget(), marker = outside.appendingPathComponent("day")
        let controller = try delayed(streams, marker, budget: budget)
        defer { controller.stop() }
        let task = try pending(marker)
        let original = try Data(contentsOf: marker)
        let history = SpaceActivity(root: root.path, now: task.start - 120)
        controller.observeActivity(history)
        let missing = try file("d0/missing")
        let before = controller.withStore { $0.totals(at: root.path)!.allocatedSize }
        controller.withStore { _ in streams.archive = 1_000 }
        let reads = streams.archiveReads
        budget.updateLoad(.init(loadPerCPU: 4), now: 0)
        let live = try file("d1/live")
        streams.live[0].handler([event(live, 200)])
        eventually("live updates under pressure") { controller.withStore { $0.lastEventID == 200 } }
        let after = controller.withStore { $0.totals(at: root.path)!.allocatedSize }
        XCTAssertGreaterThan(after, before)
        XCTAssertNil(controller.withStore { $0.record(at: missing.path) })
        for tick in 1..<17_280 {
            let seconds = Double(tick * 5)
            budget.updateLoad(.init(runnable: 5), now: seconds)
            controller.retryDeferredReplay(at: task.end + seconds, calibrationDue: false)
            if tick.isMultiple(of: 64) { _ = controller.currentStatus() }
        }
        _ = controller.currentStatus()
        XCTAssertEqual(try Data(contentsOf: marker), original)
        XCTAssertNil(controller.currentStatus().lastLostDeliveryDate)
        controller.retryDeferredReplay(at: task.end + 86_400, calibrationDue: false)
        eventually("deadline during pressure") { controller.currentStatus().lastLostDeliveryDate != nil }
        let expired = try Data(contentsOf: marker)
        XCTAssertNil(try pending(marker).archive)
        for seconds: Double in [86_405, 86_420, 86_425, 86_440] {
            budget.updateLoad(.init(), now: seconds)
            controller.retryDeferredReplay(at: task.end + seconds, calibrationDue: false)
        }
        _ = controller.currentStatus()
        XCTAssertEqual(try Data(contentsOf: marker), expired)
        XCTAssertEqual(streams.archiveReads, reads)
        XCTAssertTrue(streams.readers.isEmpty)
        XCTAssertEqual(history.report(directory: root.path, interval: 3600).net, after - before)
        XCTAssertEqual(controller.currentStatus().recoveryCount, 1)
        let start = Date()
        XCTAssertTrue(controller.calibrateFully())
        controller.verifiedFullPass(started: start, revision: controller.withStore { $0.revision })
        XCTAssertNotNil(controller.currentStatus().pendingVerificationSince)
        let snapshot = outside.appendingPathComponent("day.shidx")
        try controller.saveSnapshot(to: snapshot)
        XCTAssertNil(controller.currentStatus().pendingVerificationSince)
        XCTAssertEqual(try SnapshotStore().load(from: snapshot).lastEventID, 200)
        try assertMatchesDisk(controller)
        XCTAssertTrue(history.timelineRead(now: Date()).gaps.contains { $0.replayVerifiedAt == nil })
    }

    func testExtremeConsecutiveLiveLossesHitBudgetWithoutDroppingOrdinaryEvents() throws {
        try makeDirectories(2)
        let streams = Streams(), marker = outside.appendingPathComponent("storm")
        let controller = makeController(streams)
        controller.configureDeferredVerification(at: marker)
        controller.allowsDeferredReplay = true
        try controller.start()
        defer { controller.stop() }
        let main = try XCTUnwrap(streams.live.first)
        let missed = try file("d0/missed")
        let limit = controller.lossReplayPolicy.maximumLiveLosses
        main.handler([loss(100)])
        eventually("first reader") { streams.readers.count == 1 }
        let first = streams.readers[0]
        for i in 1..<limit { main.handler([loss(UInt64(100 + i))]) }
        _ = controller.currentStatus()
        XCTAssertFalse(first.stopped)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        let actual = try (0..<64).map { try file("d1/kept-\($0)") }
        let ordinary = actual.enumerated().map { event($0.element, UInt64(201 + $0.offset)) }
        main.handler([loss(200)] + ordinary)
        eventually("budget exhausted with live progress") {
            controller.currentStatus().pendingVerificationSince != nil && controller.withStore { $0.lastEventID == 264 }
        }
        XCTAssertTrue(first.stopped)
        XCTAssertFalse(main.stopped)
        XCTAssertNil(try pending(marker).archive)
        let cursor = controller.withStore { $0.lastEventID }
        for _ in 0..<128 { first.handler([event(missed, 50), done(100)]) }
        _ = controller.currentStatus()
        XCTAssertTrue(controller.withStore { index in actual.allSatisfy { index.record(at: $0.path) != nil } })
        XCTAssertNil(controller.withStore { $0.record(at: missed.path) })
        XCTAssertEqual(controller.withStore { $0.lastEventID }, cursor)
        XCTAssertEqual(controller.currentStatus().recoveryCount, 1)
        XCTAssertFalse(controller.currentStatus().isCaughtUp)
        let snapshot = outside.appendingPathComponent("storm.shidx")
        try controller.saveSnapshot(to: snapshot)
        let reopened = makeController(Streams(), store: try SnapshotStore().load(from: snapshot).store)
        reopened.configureDeferredVerification(at: marker)
        XCTAssertNotNil(reopened.currentStatus().lastLostDeliveryDate)
        XCTAssertEqual(reopened.withStore { $0.lastEventID }, cursor)
    }

    func testExtremeExternalRetryExhaustionDoesNotPollOrReleaseGap() throws {
        let streams = Streams(), budget = WorkBudget(), marker = outside.appendingPathComponent("external")
        let controller = try delayedExternalLoss(streams, marker: marker, budget: budget)
        defer { controller.stop() }
        let task = try pending(marker)
        let bytes = try Data(contentsOf: marker)
        let live = try XCTUnwrap(streams.live.first)
        let missed = try file("d0/missing")
        let initial = streams.archiveReads
        budget.updateLoad(.init(loadPerCPU: 4), now: 0)
        for tick in 1...2_016 {
            controller.retryDeferredReplay(at: task.end + Double(tick * 300), calibrationDue: true)
        }
        for t: Double in [5, 20, 25, 40] { budget.updateLoad(.init(), now: t) }
        controller.withStore { _ in streams.archive = 200 }
        XCTAssertEqual(streams.archiveReads, initial)
        for attempt in 1...3 {
            let id = UInt64(300 + attempt)
            live.handler([event(try file("d1/live-\(attempt)"), id)])
            eventually("new external reader") { streams.readers.count == attempt }
            let reader = try XCTUnwrap(streams.readers.last)
            XCTAssertEqual(reader.since, 10)
            reader.handler([loss(80)])
            eventually("paused after another loss") {
                controller.currentStatus().eventQueueCaughtUp && controller.withStore { $0.lastEventID == id }
            }
            XCTAssertTrue(reader.stopped)
            reader.handler([event(missed, 45), done(100)])
        }
        let checks = streams.archiveReads
        live.handler([event(try file("d1/after"), 400)])
        eventually("still live") { controller.withStore { $0.lastEventID == 400 } }
        XCTAssertEqual(streams.archiveReads, checks)
        XCTAssertEqual(streams.readers.count, 3)
        XCTAssertNil(controller.withStore { $0.record(at: missed.path) })
        XCTAssertEqual(try Data(contentsOf: marker), bytes)
        XCTAssertNil(controller.currentStatus().lastLostDeliveryDate)
        XCTAssertEqual(controller.currentStatus().recoveryCount, 1)
    }

    func testArchiveProgressBackoffAndReaderDeadlines() throws {
        let policy = LossReplay.Policy()
        var wait = LossReplay.ArchiveWait(started: 0)
        func poll(_ now: Double, _ archived: UInt64) -> TimeInterval? {
            wait.next(now: now, archived: archived, policy: policy, limit: 600, canDefer: true)
        }
        XCTAssertEqual(poll(0, 10), 0.5)
        XCTAssertEqual(poll(1, 10), 1)
        XCTAssertEqual(poll(29, 11), 0.5)
        XCTAssertEqual(poll(58.8, 11) ?? 0, 0.2, accuracy: 0.001)
        XCTAssertNil(poll(59, 11))
        XCTAssertNil(poll(120, 12))
        var other = LossReplay.ArchiveWait(started: 0)
        XCTAssertNil(other.next(now: 12, archived: 3, policy: policy, limit: 12, canDefer: false))
        var schedule = LossReplay.RetrySchedule(observed: 20, saved: .distantPast)
        let start = Date.distantPast
        for delay: TimeInterval in [60, 120, 240, 480, 960, 1920, 3600, 3600] {
            XCTAssertEqual(schedule.due.timeIntervalSince(start), delay)
            schedule.postpone(at: start, archived: 20)
        }
        schedule.postpone(at: start, archived: 21)
        XCTAssertEqual(schedule.due, start + 60)
        var reader = LossReplay(from: 10, journal: "j", policy: policy, now: 0, deferred: true)
        reader.settle(at: 100)
        reader.beginAttempt()
        _ = reader.receive([event(root, 20)], now: 100)
        _ = reader.receive([event(root, 20)], now: 200)
        XCTAssertEqual(reader.remainingReadTime(at: 220), 0)
        _ = reader.receive([event(root, 30)], now: 590)
        XCTAssertEqual(reader.remainingReadTime(at: 600), 0)
    }

    private func delayed(_ streams: Streams, _ marker: URL, budget: WorkBudget = WorkBudget()) throws -> IndexController {
        let controller = makeController(streams, budget: budget)
        controller.allowsDeferredReplay = true
        controller.configureDeferredVerification(at: marker)
        controller.lossReplayPolicy.maximumWait = 0.2
        streams.archive = 20 // Far from the fence, but covers the origin.
        try controller.start()
        streams.live[0].handler([loss(100)])
        eventually("durable range and live queue") {
            let state = controller.currentStatus()
            return state.pendingVerificationSince != nil && state.eventQueueCaughtUp
        }
        return controller
    }

    private func pending(_ url: URL) throws -> PendingVerification {
        try JSONDecoder().decode(PendingVerification.self, from: Data(contentsOf: url))
    }

    func testDeferredLiveArchiveHonorsLoadAndCommitsOnlyAfterSaving() throws {
        try makeDirectories(2)
        let marker = outside.appendingPathComponent("pending")
        let streams = Streams(), budget = WorkBudget()
        let controller = try delayed(streams, marker, budget: budget)
        defer { controller.stop() }
        let task = try pending(marker)
        XCTAssertEqual(task.archive?.liveObserved, 20)
        XCTAssertEqual(task.archive?.since, 10)
        XCTAssertEqual(task.archive?.through, 100)
        XCTAssertNil(controller.currentStatus().lastLostDeliveryDate)
        let missed = try file("d0/missed")
        let other = try file("d1/other")
        streams.live[0].handler([event(other, 200)])
        eventually("live following durable marker") { controller.withStore { $0.lastEventID == 200 } }
        let original = try Data(contentsOf: marker)
        let at = task.end + 60
        controller.retryDeferredReplay(at: at, calibrationDue: false)
        controller.withStore { _ in streams.archive = 100 }
        controller.retryDeferredReplay(at: at + 119, calibrationDue: false)
        _ = controller.currentStatus()
        XCTAssertTrue(streams.readers.isEmpty)
        budget.updateLoad(.init(loadPerCPU: 4), now: 0)
        controller.retryDeferredReplay(at: at + 120, calibrationDue: false)
        _ = controller.currentStatus()
        XCTAssertTrue(streams.readers.isEmpty)
        XCTAssertEqual(try Data(contentsOf: marker), original)
        for now: Double in [5, 20, 25, 40] { budget.updateLoad(.init(), now: now) }
        controller.retryDeferredReplay(at: at + 125, calibrationDue: false)
        eventually("retry") { streams.readers.count == 1 }
        let reader = streams.readers[0]
        XCTAssertEqual(reader.since, 10)
        XCTAssertLessThanOrEqual(controller.withStore { $0.lastEventID }, 10)
        reader.handler([event(missed, 65), done(100)])
        eventually("drained") { controller.currentStatus().eventQueueCaughtUp }
        XCTAssertNotNil(controller.currentStatus().pendingVerificationSince)
        XCTAssertEqual(controller.withStore { $0.lastEventID }, 200)
        try assertMatchesDisk(controller)
        let snapshot = outside.appendingPathComponent("saved.shidx")
        try controller.saveSnapshot(to: snapshot)
        XCTAssertNil(controller.currentStatus().pendingVerificationSince)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertEqual(try SnapshotStore().load(from: snapshot).lastEventID, 200)
        XCTAssertEqual(controller.currentStatus().recoveryCount, 1)
    }

    func testDeferredLiveArchiveSurvivesRestartAndDoesNotCertifyOldGaps() throws {
        try makeDirectories(2)
        let marker = outside.appendingPathComponent("pending"), snapshot = outside.appendingPathComponent("index")
        let streams = Streams(), controller = try delayed(streams, marker)
        let missed = try file("d0/missed")
        let live = try file("d1/data")
        streams.live[0].handler([event(live, 200)])
        eventually("new durable cursor") { controller.withStore { $0.lastEventID == 200 } }
        try controller.saveSnapshot(to: snapshot)
        controller.stop()
        let task = try pending(marker)
        let saved = try SnapshotStore().load(from: snapshot)
        XCTAssertEqual(saved.lastEventID, 200)
        XCTAssertNil(saved.store.record(at: missed.path))
        let next = Streams()
        next.archive = 205
        next.clock = 205
        let resumed = makeController(next, store: saved.store)
        resumed.allowsDeferredReplay = true
        resumed.configureDeferredVerification(at: marker)
        let history = SpaceActivity(root: root.path, now: task.start - 30)
        resumed.observeActivity(history)
        try resumed.start()
        defer { resumed.stop() }
        let main = try XCTUnwrap(next.readers.first)
        XCTAssertEqual(main.since, 200)
        main.handler([done(205)])
        resumed.withStore { _ in next.archive = 250 }
        eventually("startup boundary") { next.readers.count == 2 }
        next.readers[1].handler([done(250)])
        eventually("current startup drained") { resumed.currentStatus().eventQueueCaughtUp }
        XCTAssertNotNil(resumed.currentStatus().pendingVerificationSince)
        resumed.retryDeferredReplay(at: task.end + 1_200, calibrationDue: false)
        eventually("old range reopened") { next.readers.count == 3 }
        XCTAssertEqual(next.readers[2].since, 10)
        next.readers[2].handler([event(missed, 80), done(100)])
        eventually("settled") { resumed.currentStatus().eventQueueCaughtUp }
        try assertMatchesDisk(resumed)
        try resumed.saveSnapshot(to: snapshot)
        XCTAssertNil(resumed.currentStatus().pendingVerificationSince)
        let gaps = history.timelineRead(now: Date()).gaps
        XCTAssertTrue(gaps.contains { $0.start <= task.start && $0.end >= task.end && $0.replayVerifiedAt == nil })
        XCTAssertEqual(resumed.currentStatus().recoveryCount, 0)
    }

    func testRestartWithASecondDelayedBoundaryKeepsTheOldestOriginAndAge() throws {
        try makeDirectories(2)
        let marker = outside.appendingPathComponent("pending"), snapshot = outside.appendingPathComponent("saved")
        let streams = Streams(), first = try delayed(streams, marker)
        let missed = try file("d0/missed")
        let live = try file("d1/data")
        streams.live[0].handler([event(live, 200)])
        eventually("cursor past old range") { first.withStore { $0.lastEventID == 200 } }
        try first.saveSnapshot(to: snapshot)
        first.stop()
        let original = try pending(marker)
        let next = Streams()
        next.archive = 90
        next.clock = 220
        let saved = try SnapshotStore().load(from: snapshot)
        let controller = makeController(next, store: saved.store)
        controller.allowsDeferredReplay = true
        controller.lossReplayPolicy.maximumWait = 0.5
        controller.configureDeferredVerification(at: marker)
        try controller.start()
        defer { controller.stop() }
        let primary = try XCTUnwrap(next.readers.first)
        let later = try file("d1/later")
        primary.handler([done(200), event(later, 250)])
        eventually("new lag also deferred") { controller.currentStatus().eventQueueCaughtUp }
        let combined = try pending(marker)
        XCTAssertEqual(combined.archive?.since, original.archive?.since)
        XCTAssertEqual(combined.archive?.through, 250)
        XCTAssertEqual(combined.end, original.end)
        XCTAssertNil(controller.currentStatus().lastLostDeliveryDate)
        controller.withStore { _ in next.archive = 200 }
        controller.retryDeferredReplay(at: original.end + 120, calibrationDue: false)
        _ = controller.currentStatus()
        XCTAssertEqual(next.readers.count, 1, "The old fence alone is insufficient")
        controller.withStore { _ in next.archive = 300 }
        controller.retryDeferredReplay(at: original.end + 240, calibrationDue: false)
        eventually("combined range opened") { next.readers.count == 2 }
        XCTAssertEqual(next.readers[1].since, 10)
        next.readers[1].handler([event(missed, 80), event(live, 200), event(later, 250), done(300)])
        eventually("combined range drained") { controller.currentStatus().eventQueueCaughtUp }
        try assertMatchesDisk(controller)
        try controller.saveSnapshot(to: snapshot)
        XCTAssertNil(controller.currentStatus().pendingVerificationSince)
        XCTAssertEqual(controller.currentStatus().recoveryCount, 0)
    }

    func testDeferredReaderCannotCommitAfterJournalReplacement() throws {
        let marker = outside.appendingPathComponent("marker")
        let streams = Streams(), controller = try delayed(streams, marker)
        defer { controller.stop() }
        let task = try pending(marker)
        controller.withStore { _ in streams.archive = 100 }
        controller.retryDeferredReplay(at: task.end + 120, calibrationDue: false)
        eventually("late reader") { streams.readers.count == 1 }
        controller.withStore { _ in controller.readJournalID = { _ in "replacement" } }
        streams.readers[0].handler([done(100)])
        eventually("changed journal needs recovery") { controller.currentStatus().recoveryCount == 2 }
        XCTAssertTrue(streams.readers[0].stopped)
        XCTAssertNotNil(controller.currentStatus().pendingVerificationSince)
    }

    func testExpiryRegressionAndFailedReaderKeepOriginalEvidence() throws {
        for failure in ["age", "due", "regression", "timeout", "purged", "loss"] {
            let marker = outside.appendingPathComponent(failure)
            let streams = Streams(), controller = try delayed(streams, marker)
            defer { controller.stop() }
            let task = try pending(marker)
            controller.withStore { _ in streams.archive = failure == "regression" ? 19 : 101 }
            controller.retryDeferredReplay(at: task.end + (failure == "age" ? 86_400 : 120),
                                           calibrationDue: failure == "due")
            if ["timeout", "purged", "loss"].contains(failure) {
                eventually("reader") { streams.readers.count == 1 }
                if failure == "purged" {
                    streams.readers[0].handler([event(root, 80, UInt32(kFSEventStreamEventFlagMustScanSubDirs)), done(100)])
                } else if failure == "loss" { streams.live[0].handler([loss(200)]) }
            }
            eventually("scheduled calibration") { controller.currentStatus().lastLostDeliveryDate != nil }
            XCTAssertNil(try pending(marker).archive)
            if failure != "loss" {
                XCTAssertEqual(try pending(marker).start, task.start)
                XCTAssertEqual(try pending(marker).end, task.end)
            }
            streams.readers.first?.handler([done(300)])
            controller.retryDeferredReplay(at: task.end + 1_000, calibrationDue: false)
            _ = controller.currentStatus()
            XCTAssertNotNil(controller.currentStatus().pendingVerificationSince)
            XCTAssertEqual(controller.currentStatus().recoveryCount, 1)
            XCTAssertEqual(streams.readers.count, ["timeout", "purged", "loss"].contains(failure) ? 1 : 0)
        }
    }

    func testLiveNearFenceDoesNotReadEarlyOrAdvanceTheCheckpoint() throws {
        let streams = Streams(), controller = makeController(streams)
        let marker = outside.appendingPathComponent("pending")
        controller.configureDeferredVerification(at: marker)
        controller.lossReplayPolicy.maximumWait = 1
        controller.allowsDeferredReplay = true
        streams.archive = 98
        try controller.start()
        defer { controller.stop() }
        let missed = try file("missed")
        streams.live[0].handler([loss(100)])
        Thread.sleep(forTimeInterval: 0.26)
        let live = try file("live")
        streams.live[0].handler([event(live, 200)])
        eventually("still applying live changes") { controller.withStore { $0.record(at: live.path) != nil } }
        XCTAssertTrue(streams.readers.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertFalse(controller.currentStatus().eventQueueCaughtUp)
        controller.withStore {
            XCTAssertLessThanOrEqual($0.lastEventID, 10)
            streams.archive = 100
        }
        eventually("original fence reached") { !streams.readers.isEmpty }
        let reader = try XCTUnwrap(streams.readers.first)
        XCTAssertEqual(reader.since, 10)
        reader.handler([event(missed, 65), done(100)])
        eventually("journal drained") { controller.currentStatus().eventQueueCaughtUp }
        XCTAssertNil(controller.currentStatus().pendingVerificationSince)
        XCTAssertEqual(controller.currentStatus().recoveryCount, 1)
        try assertMatchesDisk(controller)
    }

    func testStalledNearFenceStillPersistsUncertaintyAndIgnoresLateClock() throws {
        let streams = Streams(), controller = makeController(streams)
        let marker = outside.appendingPathComponent("pending")
        controller.configureDeferredVerification(at: marker)
        controller.lossReplayPolicy.maximumWait = 0.1
        controller.allowsDeferredReplay = true
        streams.archive = 99
        try controller.start()
        defer { controller.stop() }
        streams.live[0].handler([loss(100)])
        eventually("bounded wait") { controller.currentStatus().pendingVerificationSince != nil }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertTrue(streams.readers.isEmpty)
        XCTAssertEqual(controller.currentStatus().recoveryCount, 1)
        XCTAssertFalse(controller.currentStatus().isCaughtUp)
        controller.withStore { _ in streams.archive = 200 }
        streams.live[0].handler([event(try file("next"), 201)])
        eventually("queue still live") { controller.currentStatus().eventQueueCaughtUp }
        XCTAssertTrue(streams.readers.isEmpty)
        XCTAssertNotNil(controller.currentStatus().pendingVerificationSince)
    }

    func testJournalSwapAfterReaderStartCannotCommitFence() throws {
        let streams = Streams(), controller = makeController(streams)
        let journal = OSAllocatedUnfairLock(initialState: "old")
        controller.readJournalID = { _ in journal.withLock { $0 } }
        try controller.start()
        defer { controller.stop() }
        let count = controller.currentStatus().recoveryCount
        streams.live[0].handler([loss(750)])
        eventually("reader opened") { !streams.readers.isEmpty }
        let reader = try XCTUnwrap(streams.readers.first)
        journal.withLock { $0 = "replaced" }
        reader.handler([done(750)])
        eventually("incompatible journal falls back") { controller.currentStatus().recoveryCount > count }
    }

    private var root: URL!
    private var outside: URL!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        root = base.appendingPathComponent("loss-\(UUID())")
        outside = base.appendingPathComponent("loss-data-\(UUID())")
        for url in [root!, outside!] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    }

    override func tearDown() {
        for url in [root!, outside!] { try? FileManager.default.removeItem(at: url) }
    }

    private var policy: LossReplay.Policy {
        .init(liveMargin: 5, historyMargin: 5, lookback: 0, settle: 0.05, firstPoll: 0.02, maximumPoll: 0.05, maximumStalls: 3)
    }

    private func makeController(_ streams: Streams, scanner: DirectoryScanner = DirectoryScanner(),
                                store: IndexStore? = nil, budget: WorkBudget = .shared) -> IndexController {
        let result = IndexController(
            rootPath: root.path, store: store, savedFSEventsUUID: FSEventsWatcher.volumeUUID(for: root.path), scanner: scanner, snapshotStore: SnapshotStore(),
            excludedPaths: [], latency: 0.01, diagnostics: nil, eventClock: { streams.clock },
            archivedEventClock: { streams.readArchive() }, workBudget: budget,
            watcherFactory: { _, since, _, handler in streams.make(since, handler) })
        result.lossReplayPolicy = policy
        result.recoveryPolicy = .init(quietSeconds: 0.05, firstRetry: 0.05, maximumRetry: 0.1, maximumWait: 1)
        return result
    }

    private func file(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data(repeating: 1, count: 5_000).write(to: url)
        return url
    }

    private func event(_ url: URL, _ id: UInt64, _ flags: UInt32 = created) -> FileSystemEvent {
        FileSystemEvent(path: url.path, flags: flags, eventID: id)
    }

    private func loss(_ id: UInt64, _ flags: UInt32 = dropped) -> FileSystemEvent {
        FileSystemEvent(path: root.path, flags: flags, eventID: id)
    }

    /// What the watcher adds when its delivery check fails.
    private func unconfirmed(after id: UInt64) -> FileSystemEvent { loss(id, FileSystemEvent.unconfirmedFlag) }

    private func done(_ id: UInt64) -> FileSystemEvent { FileSystemEvent(path: "/", flags: historyDone, eventID: id) }

    private func eventually(_ message: String, _ condition: () -> Bool, line: UInt = #line) {
        let deadline = Date() + 10
        while Date() < deadline {
            if condition() { return }
            Thread.sleep(forTimeInterval: 0.005)
        }
        XCTFail(message, line: line)
    }

    private func settled(_ controller: IndexController, line: UInt = #line) {
        eventually("event work", {
            let status = controller.currentStatus()
            return status.pendingEventCount + status.deferredEventCount + status.queuedDeepScanCount == 0
        }, line: line)
    }

    private func assertMatchesDisk(_ controller: IndexController, line: UInt = #line) throws {
        let fresh = IndexStore(rootPath: root.path, records: try DirectoryScanner().scan(root: root.path).records)
        XCTAssertEqual(controller.withStore { $0.records }, fresh.records, line: line)
        XCTAssertEqual(controller.withStore { $0.totals }, fresh.totals, line: line)
    }

    /// An event makes the index list its parent, so lost files need their own directories.
    private func makeDirectories(_ count: Int) throws {
        for n in 0..<count {
            try FileManager.default.createDirectory(at: root.appendingPathComponent("d\(n)"), withIntermediateDirectories: true)
        }
    }

    func testRepeatedLossDuringReplayKeepsOrdinaryEventsAndRejectsLateReader() throws {
        for repeated in [UInt32(kFSEventStreamEventFlagKernelDropped), dropped] {
            let streams = Streams(), controller = makeController(streams)
            controller.lossReplayPolicy.maximumLiveLosses = 2
            let marker = outside.appendingPathComponent("verify-\(repeated)")
            controller.configureDeferredVerification(at: marker)
            try makeDirectories(2)
            try controller.start()
            defer { controller.stop() }
            let main = try XCTUnwrap(streams.live.first)
            main.handler([loss(100)])
            eventually("reader started") { streams.readers.count == 1 }
            let reader = try XCTUnwrap(streams.readers.first)
            let skipped = try file("d0/skipped-\(repeated)")
            let delivered = try file("d1/live-\(repeated)")
            if repeated == dropped { main.handler([loss(110)]) }
            main.handler([loss(120, repeated), event(delivered, 130)])
            eventually("durable fallback plus live changes") {
                controller.currentStatus().pendingVerificationSince != nil &&
                controller.withStore { $0.record(at: delivered.path) != nil }
            }
            XCTAssertTrue(reader.stopped)
            reader.handler([event(skipped, 200), done(201)])
            XCTAssertNil(controller.withStore { $0.record(at: skipped.path) })
            XCTAssertEqual(controller.currentStatus().recoveryCount, 1)
            XCTAssertFalse(main.stopped)
            XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
            XCTAssertFalse(controller.currentStatus().isCaughtUp)
        }
    }

    func testSecondaryFailureDefersOnlyWithValidLiveCoverage() throws {
        for failure in ["timeout", "rejected", "kernel", "wrapped", "no-marker"] {
            let streams = Streams(), controller = makeController(streams)
            let marker = outside.appendingPathComponent(failure)
            if failure == "no-marker" {
                controller.configureDeferredVerification(at: marker.appendingPathComponent("missing"))
            } else { controller.configureDeferredVerification(at: marker) }
            controller.lossReplayPolicy.maximumWait = 0.2
            streams.readersStart = failure != "rejected"
            try controller.start()
            defer { controller.stop() }
            let main = try XCTUnwrap(streams.live.first)
            main.handler([loss(100)])
            eventually("reader started") { !streams.readers.isEmpty }
            if failure == "kernel" || failure == "wrapped" {
                let flags = failure == "kernel" ? kFSEventStreamEventFlagKernelDropped : kFSEventStreamEventFlagEventIdsWrapped
                streams.readers[0].handler([loss(200, UInt32(flags))])
            }
            if failure == "wrapped" || failure == "no-marker" {
                eventually("untrusted coverage requires recovery") { controller.currentStatus().recoveryCount == 2 }
                XCTAssertNil(controller.currentStatus().pendingVerificationSince)
            } else {
                eventually("stable stream remains live") {
                    let status = controller.currentStatus()
                    return status.pendingVerificationSince != nil && status.eventQueueCaughtUp
                }
                XCTAssertFalse(main.stopped)
                XCTAssertEqual(controller.currentStatus().recoveryCount, 1)
            }
        }
    }

    func testScopedLossRepairsOnlyTheHintAndKeepsWholeVolumePending() throws {
        try makeDirectories(3)
        let streams = Streams(), controller = makeController(streams)
        controller.configureDeferredVerification(at: outside.appendingPathComponent("verify"))
        let activity = SpaceActivity(root: root.path)
        controller.observeActivity(activity)
        try controller.start()
        defer { controller.stop() }
        let missed = try file("d0/missing"), unknown = try file("d1/unknown"), live = try file("d2/live")
        let flags = UInt32(kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagMustScanSubDirs)
        let target = root.appendingPathComponent("d0")
        streams.live[0].handler([event(target, 100, flags), event(live, 101)])
        eventually("live work settled") { controller.withStore { $0.record(at: live.path) != nil } }
        settled(controller)
        let path = try XCTUnwrap(controller.takeLocalRepair())
        XCTAssertEqual(path, target.path)
        guard case .segment(let segment) = controller.calibrateSegment(under: path) else { return XCTFail("missing segment") }
        XCTAssertTrue(segment.installed && segment.covered && segment.isLast)
        XCTAssertTrue(controller.finishCalibration(under: path, covered: true, directories: 1, duration: 0))
        XCTAssertNotNil(controller.withStore { $0.record(at: missed.path) })
        XCTAssertNil(controller.withStore { $0.record(at: unknown.path) })
        XCTAssertNotNil(controller.currentStatus().pendingVerificationSince)
        XCTAssertEqual(controller.currentStatus().recoveryCount, 1)
        XCTAssertFalse(activity.chartHistory(directory: root.path, now: Date()).gaps.isEmpty)
        guard case .segment(let full) = controller.calibrateSegment() else { return XCTFail("missing full check") }
        XCTAssertTrue(full.installed && full.covered && full.isLast)
        try assertMatchesDisk(controller)
    }

    func testHintsMergeExpireAndExcludeOtherRoots() {
        var hints = LocalRepairHints()
        let paths = ["/disk/sub/leaf", "/disk/sub", "/disk", "/disk-other", "/disk/../other", "/disk/last"]
        hints.collect(paths.map { FileSystemEvent(path: $0, flags: dropped, eventID: 1) }, root: "/disk", now: 1)
        XCTAssertEqual(hints.take(now: 2) { _ in true }, "/disk/sub")
        XCTAssertNil(hints.take(now: 3) { _ in true })
        XCTAssertEqual(hints.take(now: 12) { _ in true }, "/disk/last")
        hints.collect([event(root, 2, dropped)], root: "/", now: 13)
        XCTAssertNil(hints.take(now: 80) { _ in true })
        XCTAssertTrue(ReconciliationPlanner.shouldRebuildAll(recordCount: 500000, directPathCount: 1,
                                                             deepRootCount: 1, estimatedDeepRecords: 300000))
        XCTAssertTrue(ReconciliationPlanner.shouldRebuildAll(recordCount: 100784, directPathCount: 1,
                                                             deepRootCount: 1, estimatedDeepRecords: 100000, scopedSubtree: true))
        XCTAssertFalse(ReconciliationPlanner.shouldRebuildAll(recordCount: 500000, directPathCount: 1,
                                                              deepRootCount: 1, estimatedDeepRecords: 300000, scopedSubtree: true))
    }

    func testDisjointPendingGapsSurviveRestartWithoutChangingHistoryFormat() throws {
        let now = Date(), marker = outside.appendingPathComponent("verify")
        let old = MonitoringGap(start: now - 100, end: now - 90)
        let legacy = try JSONDecoder().decode(PendingVerification.self, from: JSONEncoder().encode(old))
        let pending = PendingVerification(previous: legacy, since: now - 20, until: now - 10)
        let merged = PendingVerification(previous: pending, since: now - 12, until: now)
        let encoded = try JSONEncoder().encode(merged)
        try encoded.write(to: marker)
        XCTAssertEqual(try JSONDecoder().decode(MonitoringGap.self, from: encoded).start, now - 20)
        let restored = try JSONDecoder().decode(PendingVerification.self, from: encoded)
        XCTAssertEqual(restored.gaps.map(\.start), [now - 100, now - 20])
        let controller = makeController(Streams())
        controller.configureDeferredVerification(at: marker)
        XCTAssertEqual(controller.currentStatus().pendingVerificationSince, now)
        let activity = SpaceActivity(root: root.path, now: now - 200)
        controller.observeActivity(activity)
        let gaps = activity.chartHistory(directory: root.path, now: now + 1).gaps
        XCTAssertEqual(gaps.map(\.lowerBound), [now - 100, now - 20])
        XCTAssertEqual(gaps.map(\.upperBound), [now - 90, now])
        var latest = pending
        for i in 1...50 {
            let first = now + Double(2 * i)
            latest = PendingVerification(previous: latest, since: first, until: first + 1)
        }
        XCTAssertEqual(latest.gaps.count, 32)
        XCTAssertEqual(latest.gaps.first?.start, old.start)
        XCTAssertEqual(latest.end, now + 101)
    }

    func testDurableDeferredKernelLossKeepsLiveEventsAndRequiresANewerPass() throws {
        let url = outside.appendingPathComponent("verify")
        let streams = Streams(), controller = makeController(streams)
        controller.readJournalID = { _ in "test-journal" }
        controller.configureDeferredVerification(at: url)
        let activity = SpaceActivity(root: root.path)
        controller.observeActivity(activity)
        try controller.start()
        defer { controller.stop() }
        let count = controller.currentStatus().recoveryCount
        let early = Date.distantPast
        let later = try file("later")
        streams.live[0].handler([loss(101, UInt32(kFSEventStreamEventFlagKernelDropped |
            kFSEventStreamEventFlagMustScanSubDirs)), event(later, 102)])
        eventually("ordinary changes in the same callback survive") {
            controller.withStore { $0.record(at: later.path) != nil }
        }
        let status = controller.currentStatus()
        let lossDate = try XCTUnwrap(status.pendingVerificationSince)
        XCTAssertFalse(status.isCaughtUp)
        XCTAssertFalse(activity.chartHistory(directory: root.path, now: Date()).gaps.isEmpty)
        XCTAssertEqual(status.recoveryCount, count)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let restarted = makeController(Streams())
        restarted.configureDeferredVerification(at: url)
        XCTAssertEqual(restarted.currentStatus().pendingVerificationSince, lossDate)
        controller.verifiedFullPass(started: early, revision: 0)
        XCTAssertNotNil(controller.currentStatus().pendingVerificationSince)
        let checkpoint = outside.appendingPathComponent("verified.shidx")
        let start = Date()
        XCTAssertTrue(controller.finishCalibration(covered: true, directories: 1, duration: 0))
        controller.verifiedFullPass(started: start, revision: controller.withStore { $0.revision })
        XCTAssertNotNil(controller.currentStatus().pendingVerificationSince)
        try controller.saveSnapshot(to: checkpoint)
        XCTAssertNil(controller.currentStatus().pendingVerificationSince)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testChangedJournalCannotUseDeferredVerification() throws {
        let streams = Streams(), controller = makeController(streams)
        controller.readJournalID = { _ in "old-journal" }
        controller.configureDeferredVerification(at: outside.appendingPathComponent("verify"))
        try controller.start()
        defer { controller.stop() }
        let count = controller.currentStatus().recoveryCount
        controller.readJournalID = { _ in "new-journal" }
        streams.live[0].handler([loss(101, UInt32(kFSEventStreamEventFlagKernelDropped))])
        eventually("journal changed") { controller.currentStatus().recoveryCount > count }
        XCTAssertNil(controller.currentStatus().pendingVerificationSince)
    }

    func testCannotDeferKernelLossWithoutDurableMarker() throws {
        let streams = Streams(), controller = makeController(streams)
        controller.readJournalID = { _ in "test-journal" }
        controller.configureDeferredVerification(at: outside.appendingPathComponent("missing/verify"))
        try controller.start()
        defer { controller.stop() }
        let count = controller.currentStatus().recoveryCount
        streams.live[0].handler([loss(101, UInt32(kFSEventStreamEventFlagKernelDropped))])
        eventually("fallback scan") { controller.currentStatus().recoveryCount > count }
        XCTAssertNil(controller.currentStatus().pendingVerificationSince)
    }

    func testCursorPrecedesTheStallAndAllowsForDisorder() {
        typealias Point = LossReplay.Trail.Point
        let policy = LossReplay.Policy(), opened = Date(timeIntervalSince1970: 1_000)
        var trail = LossReplay.Trail(start: 10, date: opened)
        XCTAssertEqual(trail.point(beforeLossAt: 100, policy: policy), Point(cursor: 10, date: opened))
        for second in 0...30 {
            trail.record(1_000_000 + UInt64(second) * 10_000, now: Double(second), date: opened + Double(second),
                         policy: policy)
        }
        XCTAssertEqual(trail.point(beforeLossAt: 30, policy: policy),
                       Point(cursor: 1_200_000 - policy.liveMargin, date: opened + 20))
        // The queue drains after a stall and jumps ahead just before the notice.
        // The computer also slept for an hour, which the uptime does not show.
        trail.record(9_000_000, now: 50, date: opened + 3_650, policy: policy)
        XCTAssertEqual(trail.point(beforeLossAt: 50.1, policy: policy),
                       Point(cursor: 1_300_000 - policy.liveMargin, date: opened + 30))
        var recent = LossReplay.Trail(start: 950_000, date: opened)
        recent.record(1_000_000, now: 0, date: opened + 5, policy: policy)
        XCTAssertEqual(recent.point(beforeLossAt: 20, policy: policy), Point(cursor: 950_000, date: opened + 5))
    }

    func testReadWithoutRealProgressCountsAsStalled() {
        var replay = LossReplay(from: 1_000, journal: "", policy: .init(historyMargin: 400, maximumStalls: 2), now: 0)
        replay.settle(at: 1_000_000)
        XCTAssertEqual(replay.receive([.init(path: "/a", flags: 0, eventID: 1_410), loss(1_500)]).outcome, .retry)
        XCTAssertEqual(replay.from, 1_010)
        replay.beginAttempt()
        XCTAssertEqual(replay.receive([.init(path: "/a", flags: 0, eventID: 1_420), loss(1_500)]).outcome, .unusable)
    }

    func testOverloadHoldsTheCursorUntilLiveChangesAreApplied() throws {
        let streams = Streams(), budget = WorkBudget()
        let controller = makeController(streams, budget: budget)
        let activity = SpaceActivity(root: root.path)
        controller.observeActivity(activity)
        try controller.start()
        defer { controller.stop() }
        let path = try file("burst")
        let before = controller.withStore { $0.lastEventID }
        budget.updateLoad(.init(loadPerCPU: 4), now: 0)
        for id in UInt64(20)...80 { streams.live[0].handler([event(path, id)]) }
        let pending = controller.currentStatus()
        XCTAssertEqual(pending.pendingEventCount, 1)
        XCTAssertEqual(pending.processedEventID, before)
        XCTAssertNil(controller.withStore { $0.record(at: path.path) })
        eventually("Bounded wait even under sustained pressure") {
            controller.withStore { $0.lastEventID == 80 }
        }
        try assertMatchesDisk(controller)
        let other = try file("resume")
        streams.live[0].handler([event(other, 81)])
        budget.updateLoad(.init(), now: 1)
        budget.updateLoad(.init(), now: 16)
        budget.updateLoad(.init(), now: 21)
        budget.updateLoad(.init(), now: 36)
        eventually("resume") { controller.withStore { $0.lastEventID == 81 } }
        try assertMatchesDisk(controller)
    }

    func testStopInvalidatesDelayedTurnWithoutAcknowledgingIt() throws {
        let streams = Streams(), budget = WorkBudget()
        let controller = makeController(streams, budget: budget)
        try controller.start()
        let before = controller.withStore { $0.lastEventID }
        budget.updateLoad(.init(thermal: .critical), now: 1)
        let path = try file("deferred")
        streams.live[0].handler([event(path, 20)])
        XCTAssertEqual(controller.currentStatus().pendingEventCount, 1)
        controller.stop()
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(controller.withStore { $0.lastEventID }, before)
        XCTAssertNil(controller.withStore { $0.record(at: path.path) })
    }

    func testLossReadsOnlyTheMissingRangeAndHoldsTheCheckpoint() throws {
        let streams = Streams(), controller = makeController(streams), activity = SpaceActivity(root: root.path)
        controller.observeActivity(activity)
        // An event in a directory can reveal its siblings, so keep the lost file elsewhere.
        try FileManager.default.createDirectory(at: root.appendingPathComponent("other"), withIntermediateDirectories: true)
        try controller.start()
        defer { controller.stop() }
        let before = controller.withStore { $0.totals(at: root.path)!.allocatedSize }
        let first = try file("first"), missed = try file("other/missed"), later = try file("later")
        streams.live[0].handler([event(first, 100)])
        eventually("first event") { controller.withStore { $0.lastEventID } == 100 }
        streams.archive = 100
        streams.live[0].handler([loss(150), event(later, 160)])
        eventually("live event during the replay") { controller.withStore { $0.record(at: later.path) != nil } }
        // Unfinished work holds the cursor as well, so wait until only the replay is left.
        settled(controller)
        XCTAssertFalse(controller.currentStatus().eventQueueCaughtUp)
        XCTAssertNil(controller.withStore { $0.record(at: missed.path) })
        XCTAssertEqual(controller.withStore { $0.lastEventID }, 95)
        let checkpoint = outside.appendingPathComponent("index.shidx")
        try controller.saveSnapshot(to: checkpoint)
        XCTAssertEqual(try SnapshotStore().load(from: checkpoint, expectedRoot: root.path).lastEventID, 95)
        Thread.sleep(forTimeInterval: 0.15)
        XCTAssertTrue(streams.readers.isEmpty, "The journal does not cover the loss yet")

        streams.archive = 200
        eventually("reader") { streams.readers.count == 1 }
        XCTAssertEqual(streams.readers[0].since, 95)
        streams.readers[0].handler([event(first, 100), event(missed, 120), event(later, 160), done(160)])
        eventually("caught up") { controller.currentStatus().eventQueueCaughtUp }
        XCTAssertTrue(streams.readers[0].stopped)
        XCTAssertFalse(streams.live[0].stopped)
        XCTAssertEqual(streams.live.count, 1)
        XCTAssertEqual(controller.currentStatus().recoveryCount, 1, "Only the initial scan")
        XCTAssertEqual(controller.withStore { $0.lastEventID }, 160)
        try assertMatchesDisk(controller)
        let report = activity.report(directory: root.path, interval: 604_800)
        XCTAssertTrue(report.gap)
        XCTAssertEqual(report.net, controller.withStore { $0.totals(at: root.path)!.allocatedSize } - before)
    }

    func testReplayContinuesAfterItsOwnLossAndThenReadsALaterOne() throws {
        let streams = Streams(), controller = makeController(streams)
        try makeDirectories(4)
        try controller.start()
        defer { controller.stop() }
        let names = try (0..<4).map { try file("d\($0)/f") }
        func indexed() -> [Bool] { controller.withStore { store in names.map { store.record(at: $0.path) != nil } } }
        streams.live[0].handler([event(names[0], 100), loss(200)])
        eventually("reader") { streams.readers.count == 1 }
        XCTAssertEqual(streams.readers[0].since, 10)
        streams.readers[0].handler([event(names[1], 150), loss(180)])
        eventually("second attempt") { streams.readers.count == 2 }
        XCTAssertEqual(streams.readers[1].since, 145)
        streams.live[0].handler([event(names[0], 300), loss(400)])
        streams.readers[1].handler([event(names[2], 190), event(names[0], 206)])
        eventually("later range") { streams.readers.count == 3 }
        XCTAssertEqual(streams.readers[2].since, 200, "Ranges have to be contiguous")
        XCTAssertEqual(indexed(), [true, true, true, false])
        XCTAssertFalse(controller.currentStatus().eventQueueCaughtUp)
        streams.readers[2].handler([event(names[3], 350), done(400)])
        eventually("caught up") { controller.currentStatus().eventQueueCaughtUp }
        XCTAssertEqual(indexed(), [true, true, true, true])
        XCTAssertEqual(controller.currentStatus().recoveryCount, 1)
        try assertMatchesDisk(controller)
    }

    /// The archived history, its later boundary check, or both can lose events.
    func testQuietExternalRestoreBoundsLegacyCursorAndNeverProbes() throws {
        let streams = Streams()
        streams.clock = 600
        streams.archive = 600
        let store = IndexStore(rootPath: root.path, records: try DirectoryScanner().scan(root: root.path).records,
                               lastEventID: 999_999)
        let controller = makeController(streams, store: store)
        controller.requiredVolume = try XCTUnwrap(RootIdentity.read(root.path)?.volumeUUID)
        controller.deliveryFile = outside.appendingPathComponent("probe")
        controller.externalSettleDelay = 0.025
        try controller.start()
        defer { controller.stop() }
        let main = try XCTUnwrap(streams.readers.first)
        XCTAssertEqual(main.since, 600)
        XCTAssertNil(main.checked)
        main.handler([done(600)])
        eventually("quiet disk caught up") { controller.currentStatus().eventQueueCaughtUp }
        XCTAssertEqual(controller.withStore { $0.lastEventID }, 600)
        XCTAssertEqual(streams.readers.count, 1)
        XCTAssertEqual(controller.currentStatus().recoveryCount, 0)
        let missed = try file("missed")
        streams.archive = 900
        main.handler([loss(800)])
        eventually("device replay") { streams.readers.count == 2 }
        let secondary = try XCTUnwrap(streams.readers.last)
        XCTAssertEqual(secondary.since, 600)
        secondary.handler([event(missed, 750), done(900)])
        eventually("loss recovered") { controller.currentStatus().eventQueueCaughtUp }
        XCTAssertEqual(controller.currentStatus().recoveryCount, 0)
        try assertMatchesDisk(controller)
    }

    private func restoredActivity(_ store: IndexStore) -> SpaceActivity {
        let now = Date()
        let total = store.totals(at: root.path)?.allocatedSize ?? 0
        let prior = SpaceActivity(root: root.path, now: now - 3600)
        let saved = prior.archive(scope: [], eventID: 500, records: store.recordCount, allocated: total, now: now - 120)
        let activity = SpaceActivity(root: root.path, now: now - 2)
        XCTAssertEqual(activity.restore(saved, scope: [], eventID: 500, records: store.recordCount, allocated: total), .exact)
        return activity
    }

    func testFirstEventAfterQuietRestoreRechecksUnarchivedInterval() throws {
        try makeDirectories(2)
        let streams = Streams()
        streams.clock = 600
        streams.archive = 600
        let store = IndexStore(rootPath: root.path, records: try DirectoryScanner().scan(root: root.path).records,
                               lastEventID: 500)
        let controller = makeController(streams, store: store)
        controller.requiredVolume = try XCTUnwrap(RootIdentity.read(root.path)?.volumeUUID)
        controller.externalSettleDelay = 0.025
        let late = try file("d0/late")
        let activity = restoredActivity(store)
        controller.observeActivity(activity)
        try controller.start()
        defer { controller.stop() }
        let main = try XCTUnwrap(streams.readers.first)
        main.handler([done(600)])
        eventually("quiet") { controller.currentStatus().eventQueueCaughtUp }
        XCTAssertFalse(controller.allowsAutomaticDiskIO)
        XCTAssertNil(activity.timelineRead(now: Date()).gaps.last?.replayVerifiedAt)
        XCTAssertNil(controller.withStore { $0.record(at: late.path) })
        let live = try file("d1/live")
        streams.archive = 800
        main.handler([event(live, 800)])
        eventually("first real change wakes the boundary reader") { streams.readers.count == 2 }
        XCTAssertTrue(controller.allowsAutomaticDiskIO)
        let tail = try XCTUnwrap(streams.readers.last)
        XCTAssertEqual(tail.since, 600)
        XCTAssertLessThanOrEqual(controller.withStore { $0.lastEventID }, 600)
        tail.handler([event(late, 700), event(live, 800), done(800)])
        eventually("caught up") { controller.currentStatus().eventQueueCaughtUp }
        XCTAssertEqual(controller.currentStatus().recoveryCount, 0)
        try assertMatchesDisk(controller)
        XCTAssertNotNil(activity.timelineRead(now: Date()).gaps.last?.replayVerifiedAt)
    }

    private func delayedArchive(_ streams: Streams, at marker: URL,
                                retries: [TimeInterval] = [0, 0, 0], history: Bool = false,
                                budget: WorkBudget = .shared) throws -> IndexController {
        streams.archive = 600
        streams.clock = 600
        let store = IndexStore(rootPath: root.path, records: try DirectoryScanner().scan(root: root.path).records,
                               lastEventID: 500)
        let controller = makeController(streams, store: store, budget: budget)
        controller.requiredVolume = try XCTUnwrap(RootIdentity.read(root.path)?.volumeUUID)
        controller.configureDeferredVerification(at: marker)
        controller.externalSettleDelay = 0.025
        controller.externalArchiveWait = 0.05
        controller.archiveRetryIntervals = retries
        if history { controller.observeActivity(restoredActivity(store)) }
        try controller.start()
        return controller
    }

    private func blockedRestartChange(underLoad: Bool) throws {
        try makeDirectories(2)
        let streams = Streams(), marker = outside.appendingPathComponent("pending")
        let controller = try delayedArchive(streams, at: marker, retries: underLoad ? [0] : [15],
                                            history: true, budget: WorkBudget())
        defer { controller.stop() }
        let main = try XCTUnwrap(streams.readers.first)
        let missing = try file("d0/offline")
        main.handler([done(600)])
        eventually("quiet") { controller.currentStatus().eventQueueCaughtUp }
        let first = try file("d1/first")
        main.handler([event(first, 800)])
        eventually("deferred") {
            controller.currentStatus().pendingVerificationSince != nil && controller.currentStatus().eventQueueCaughtUp
        }
        let activity = try XCTUnwrap(controller.withStore { $0.activity })
        let gaps = activity.timelineRead(now: Date()).gaps
        XCTAssertEqual(gaps.count, 2)
        let reads = streams.archiveReads
        let bytes = try Data(contentsOf: marker)
        controller.withStore { _ in streams.archive = 850 }
        let budget = controller.workBudget
        if underLoad { budget.updateLoad(.init(loadPerCPU: 2), now: 0) }
        let changes = try (0..<4).map { try file("d1/new-\($0)") }
        for (i, url) in changes.enumerated() { main.handler([event(url, 900 + UInt64(i))]) }
        eventually("live processing continues") { controller.withStore { $0.lastEventID == 903 } }
        for _ in 0..<4 { controller.retryDeferredReplay(at: Date(), calibrationDue: false) }
        _ = controller.currentStatus()
        XCTAssertEqual(streams.archiveReads, reads)
        XCTAssertEqual(try Data(contentsOf: marker), bytes)
        if underLoad {
            for t: Double in [5, 20] { budget.updateLoad(.init(), now: t) }
        } else {
            // Release the backoff without a 15-second wall-clock sleep.
            controller.withStore { _ in controller.archiveRetryIntervals = [0] }
        }
        controller.retryDeferredReplay(at: Date(), calibrationDue: false)
        _ = controller.currentStatus()
        XCTAssertEqual(streams.readers.count, 2, "Blocked live callback lost its only opportunity")
        guard streams.readers.count == 2 else { return }
        let reader = streams.readers[1]
        XCTAssertEqual(reader.since, 600)
        for _ in 0..<5 { controller.retryDeferredReplay(at: Date(), calibrationDue: false) }
        _ = controller.currentStatus()
        XCTAssertEqual(streams.readers.count, 2)
        reader.handler([event(missing, 700), event(first, 800), done(850)])
        eventually("replay drained") { controller.currentStatus().eventQueueCaughtUp }
        try assertMatchesDisk(controller)
        XCTAssertTrue(activity.timelineRead(now: Date()).gaps.allSatisfy { $0.replayVerifiedAt == nil })
        try controller.saveSnapshot(to: outside.appendingPathComponent("after.shidx"))
        let verified = activity.timelineRead(now: Date()).gaps
        XCTAssertEqual(verified.map { $0.start..<$0.end }, gaps.map { $0.start..<$0.end })
        XCTAssertTrue(verified.allSatisfy { $0.replayVerifiedAt != nil })
        XCTAssertNil(controller.currentStatus().pendingVerificationSince)
        XCTAssertEqual(controller.currentStatus().recoveryCount, 0)
    }

    func testRestartArchiveResumesAfterBusyLiveBurst() throws {
        try blockedRestartChange(underLoad: true)
    }

    func testRestartArchiveResumesAfterEarlyLiveBurst() throws {
        try blockedRestartChange(underLoad: false)
    }

    func testRestartArchiveExpiresBlockedActivityWithoutProbingOrSpendingAnAttempt() throws {
        try makeDirectories(2)
        let streams = Streams(), marker = outside.appendingPathComponent("pending")
        let controller = try delayedArchive(streams, at: marker, retries: [15], budget: WorkBudget())
        defer { controller.stop() }
        let main = try XCTUnwrap(streams.readers.first)
        main.handler([done(600)])
        eventually("quiet") { controller.currentStatus().eventQueueCaughtUp }
        main.handler([event(try file("d1/start"), 800)])
        eventually("deferred") {
            controller.currentStatus().pendingVerificationSince != nil && controller.currentStatus().eventQueueCaughtUp
        }
        let reads = streams.archiveReads
        let bytes = try Data(contentsOf: marker)
        controller.withStore { _ in streams.archive = 850 }
        main.handler([event(try file("d1/early"), 900)])
        eventually("processed") { controller.withStore { $0.lastEventID == 900 } }
        controller.withStore { _ in
            controller.archiveRetryIntervals = [0]
            controller.restartActivityWindow = 0
        }
        let probes = OSAllocatedUnfairLock(initialState: 0)
        let readRoot = controller.readRoot
        controller.readRoot = { path in
            probes.withLock { $0 += 1 }
            return readRoot(path)
        }
        controller.retryDeferredReplay(at: Date(), calibrationDue: false)
        controller.withStore { _ in controller.restartActivityWindow = 30 }
        for _ in 0..<100 { controller.retryDeferredReplay(at: Date(), calibrationDue: false) }
        _ = controller.currentStatus()
        XCTAssertEqual(probes.withLock { $0 }, 0)
        XCTAssertEqual(streams.archiveReads, reads)
        XCTAssertEqual(try Data(contentsOf: marker), bytes)
        main.handler([event(try file("d1/fresh"), 950)])
        eventually("genuine change retains the single attempt") { streams.readers.count == 2 }
    }

    func testDelayedExternalArchiveRetriesOnRealChangeAndChecksBeforeClearing() throws {
        try makeDirectories(2)
        let streams = Streams(), marker = outside.appendingPathComponent("verify")
        let controller = try delayedArchive(streams, at: marker, history: true)
        let activity = try XCTUnwrap(controller.withStore { $0.activity })
        defer { controller.stop() }
        let main = try XCTUnwrap(streams.readers.first)
        let missing = try file("d0/offline")
        main.handler([done(600)])
        eventually("quiet boundary") { controller.currentStatus().eventQueueCaughtUp }
        let live = try file("d1/live")
        main.handler([event(live, 800)])
        eventually("still live") {
            let status = controller.currentStatus()
            return status.pendingVerificationSince != nil && status.eventQueueCaughtUp
        }
        XCTAssertNil(controller.currentStatus().lastLostDeliveryDate)
        XCTAssertFalse(controller.currentStatus().isCaughtUp)
        let bytes = try Data(contentsOf: marker)
        let boundary = try XCTUnwrap(JSONDecoder().decode(PendingVerification.self, from: bytes).archive)
        XCTAssertEqual(boundary.since, 600)
        XCTAssertEqual(boundary.through, 800)
        let restored = makeController(Streams())
        restored.configureDeferredVerification(at: marker)
        XCTAssertNil(restored.currentStatus().lastLostDeliveryDate)
        XCTAssertNotNil(restored.currentStatus().pendingVerificationSince)
        streams.archive = 780
        let more = try file("d1/more")
        main.handler([event(more, 900)])
        eventually("updates continue") { controller.withStore { $0.record(at: more.path) != nil } }
        streams.archive = 850
        main.handler([done(850)])
        Thread.sleep(forTimeInterval: 0.12)
        XCTAssertEqual(streams.readers.count, 1, "Idle, historical and synthetic events must not start a retry")
        XCTAssertEqual(try Data(contentsOf: marker), bytes)
        XCTAssertNil(controller.withStore { $0.record(at: missing.path) })
        let next = try file("d1/next")
        main.handler([event(next, 950)])
        eventually("archive now covers the original fence") { streams.readers.count == 2 }
        let tail = try XCTUnwrap(streams.readers.last)
        XCTAssertEqual(tail.since, 600)
        XCTAssertNotNil(controller.currentStatus().pendingVerificationSince)
        tail.handler([event(missing, 700), event(live, 800), done(850)])
        eventually("tail merged") { controller.currentStatus().eventQueueCaughtUp }
        XCTAssertNotNil(controller.currentStatus().pendingVerificationSince, "A replay is not a checkpoint")
        try assertMatchesDisk(controller)
        let unverified = activity.timelineRead(now: Date()).gaps
        XCTAssertEqual(unverified.count, 2)
        XCTAssertTrue(unverified.allSatisfy { $0.replayVerifiedAt == nil })
        let snapshot = outside.appendingPathComponent("archive.shidx")
        try controller.saveSnapshot(to: snapshot)
        let verified = activity.timelineRead(now: Date()).gaps
        XCTAssertEqual(verified.count, 2)
        XCTAssertTrue(verified.allSatisfy { $0.replayVerifiedAt != nil })
        XCTAssertEqual(verified.map { $0.start..<$0.end }, unverified.map { $0.start..<$0.end })
        XCTAssertNil(controller.currentStatus().pendingVerificationSince)
        XCTAssertNil(controller.currentStatus().lastLostDeliveryDate)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertEqual(controller.currentStatus().recoveryCount, 0)
        XCTAssertTrue(try SnapshotStore().load(from: snapshot).store.records == controller.withStore { $0.records })
    }

    func testDelayedArchiveBudgetAndLaterKernelDrop() throws {
        let streams = Streams(), marker = outside.appendingPathComponent("verify")
        let controller = try delayedArchive(streams, at: marker, retries: [0])
        defer { controller.stop() }
        let main = try XCTUnwrap(streams.readers.first)
        main.handler([done(600), event(try file("first"), 700)])
        eventually("archive pending") { controller.currentStatus().pendingVerificationSince != nil }
        let first = try Data(contentsOf: marker)
        main.handler([event(try file("second"), 800)])
        eventually("live 800") { controller.withStore { $0.lastEventID >= 800 } }
        streams.archive = 950
        main.handler([event(try file("third"), 900)])
        eventually("live 900") { controller.withStore { $0.lastEventID >= 900 } }
        XCTAssertEqual(streams.readers.count, 1)
        XCTAssertNil(controller.currentStatus().lastLostDeliveryDate)
        XCTAssertEqual(try Data(contentsOf: marker), first)
        let flags = UInt32(kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagMustScanSubDirs)
        main.handler([loss(999, flags)])
        eventually("a real loss still brings calibration forward") { controller.currentStatus().lastLostDeliveryDate != nil }
        XCTAssertNil(try JSONDecoder().decode(PendingVerification.self, from: Data(contentsOf: marker)).archive)
        let reopened = makeController(Streams())
        reopened.configureDeferredVerification(at: marker)
        XCTAssertNotNil(reopened.currentStatus().lastLostDeliveryDate)
    }

    func testDelayedArchiveReopensOriginalFenceAcrossRestart() throws {
        try checkReopenedArchive()
    }

    func testExtendedTailRejectsRescanEvenOnCompletionRecord() throws {
        try checkReopenedArchive(rescanOnCompletion: true)
    }

    func testExtendedTailRejectsSeparateRescanBeforeCompletion() throws {
        try checkReopenedArchive(rescanOnCompletion: false)
    }

    private func checkReopenedArchive(rescanOnCompletion: Bool? = nil) throws {
        try makeDirectories(2)
        let streams = Streams(), marker = outside.appendingPathComponent("verify")
        let controller = try delayedArchive(streams, at: marker)
        let snapshot = outside.appendingPathComponent("resume.shidx")
        let missing = try file("d0/offline")
        let first = try file("d1/first")
        let main = try XCTUnwrap(streams.readers.first)
        main.handler([done(600), event(first, 800)])
        eventually("live checkpoint") {
            let status = controller.currentStatus()
            return status.eventQueueCaughtUp && status.pendingVerificationSince != nil
        }
        XCTAssertNil(controller.withStore { $0.record(at: missing.path) })
        try controller.saveSnapshot(to: snapshot)
        controller.stop()
        let next = Streams()
        next.clock = 900
        next.archive = 900
        let saved = try SnapshotStore().load(from: snapshot)
        XCTAssertEqual(saved.lastEventID, 800)
        let restarted = makeController(next, store: saved.store)
        restarted.requiredVolume = try XCTUnwrap(RootIdentity.read(root.path)?.volumeUUID)
        restarted.configureDeferredVerification(at: marker)
        restarted.externalSettleDelay = 0.025
        // Model retained history that already covered the pending interval.
        // A brand-new history intentionally ignores gaps before its origin.
        let pending = try JSONDecoder().decode(PendingVerification.self, from: Data(contentsOf: marker))
        let activity = SpaceActivity(root: root.path, now: pending.start - 60)
        restarted.observeActivity(activity)
        let before = activity.chartHistory(directory: root.path, now: Date()).gaps
        XCTAssertEqual(before.map(\.lowerBound), [pending.start])
        XCTAssertEqual(before.map(\.upperBound), [pending.end])
        try restarted.start()
        defer { restarted.stop() }
        let primary = try XCTUnwrap(next.readers.first)
        primary.handler([done(900)])
        eventually("quiet after restart") { restarted.currentStatus().eventQueueCaughtUp }
        XCTAssertEqual(next.readers.count, 1)
        XCTAssertNotNil(restarted.currentStatus().pendingVerificationSince)
        XCTAssertNil(restarted.currentStatus().lastLostDeliveryDate)
        let last = try file("d1/last")
        next.archive = 1100
        primary.handler([event(last, 1000)])
        eventually("original overlap") { next.readers.count == 2 }
        let tail = try XCTUnwrap(next.readers.last)
        XCTAssertEqual(tail.since, 600)
        if let rescanOnCompletion {
            let rescan = UInt32(kFSEventStreamEventFlagMustScanSubDirs)
            let invalid = event(root, 1100, rescan | (rescanOnCompletion ? historyDone : 0))
            tail.handler(rescanOnCompletion ? [invalid] : [invalid, done(1100)])
            eventually("drained") { restarted.currentStatus().eventQueueCaughtUp }
            try restarted.saveSnapshot(to: snapshot)
            XCTAssertNotNil(restarted.currentStatus().pendingVerificationSince)
            XCTAssertNotNil(restarted.currentStatus().lastLostDeliveryDate)
            XCTAssertNil(try self.pending(marker).archive)
            XCTAssertFalse(primary.stopped)
            XCTAssertTrue(activity.timelineRead(now: Date()).gaps.allSatisfy { $0.replayVerifiedAt == nil })
            return
        }
        tail.handler([event(missing, 700), event(first, 800), event(last, 1000), done(1100)])
        eventually("settled") { restarted.currentStatus().eventQueueCaughtUp }
        try restarted.saveSnapshot(to: snapshot)
        XCTAssertNil(restarted.currentStatus().pendingVerificationSince)
        XCTAssertEqual(activity.chartHistory(directory: root.path, now: Date()).gaps, before)
        try assertMatchesDisk(restarted)
    }

    func testDelayedArchiveCannotReplaceAHardLossOrFailedReader() throws {
        for hardLoss in [false, true] {
            let streams = Streams(), marker = outside.appendingPathComponent("verify-\(hardLoss)")
            if hardLoss {
                let old = PendingVerification(previous: nil, since: Date() - 10, until: Date() - 5)
                try JSONEncoder().encode(old).write(to: marker)
            }
            let controller = try delayedArchive(streams, at: marker)
            defer { controller.stop() }
            let primary = try XCTUnwrap(streams.readers.first)
            primary.handler([done(600), event(try file("data-\(hardLoss)"), 800)])
            eventually("archive timeout") { controller.currentStatus().eventQueueCaughtUp }
            if !hardLoss {
                XCTAssertNil(controller.currentStatus().lastLostDeliveryDate)
                streams.readersStart = false
                streams.archive = 1000
                primary.handler([event(try file("trigger"), 950)])
            }
            eventually("urgent check remains scheduled") { controller.currentStatus().lastLostDeliveryDate != nil }
            XCTAssertNil(try JSONDecoder().decode(PendingVerification.self, from: Data(contentsOf: marker)).archive)
        }
    }

    func testActivityRetryScheduleUsesUptimeAndABoundedBudget() {
        let start = Date()
        var schedule = LossReplay.RetrySchedule(observed: 10, saved: start, uptime: 10)
        func due(_ uptime: Double) -> Bool {
            schedule.isDue(.activity, at: start + 7 * 86400, uptime: uptime, activityIntervals: [15, 60, 300])
        }
        for (instant, cursor) in [(25.0, UInt64(12)), (85, 12), (385, 14)] {
            XCTAssertFalse(due(instant - 0.01))
            XCTAssertTrue(due(instant))
            schedule.postpone(at: start, archived: cursor, uptime: instant)
        }
        XCTAssertFalse(due(100_000))
        XCTAssertEqual(schedule.last, 14)
        XCTAssertEqual(schedule.attempts, 3)
    }

    private func delayedExternalLoss(_ streams: Streams, marker: URL, budget: WorkBudget = WorkBudget(),
                                     attempts: Int = 3) throws -> IndexController {
        try makeDirectories(2)
        let controller = makeController(streams, budget: budget)
        controller.requiredVolume = try XCTUnwrap(RootIdentity.read(root.path)?.volumeUUID)
        controller.configureDeferredVerification(at: marker)
        controller.archiveRetryIntervals = Array(repeating: 0, count: attempts)
        controller.lossReplayPolicy.maximumWait = 0.4
        controller.observeActivity(SpaceActivity(root: root.path, now: Date() - 120))
        streams.archive = 30
        try controller.start()
        streams.live[0].handler([loss(100)])
        eventually("external range is durable") {
            let status = controller.currentStatus()
            return status.pendingVerificationSince != nil && status.eventQueueCaughtUp
        }
        return controller
    }

    func testExternalLiveLossNeedsActivityAndPressureReliefBeforeRetry() throws {
        let streams = Streams(), marker = outside.appendingPathComponent("pending"), budget = WorkBudget()
        let controller = try delayedExternalLoss(streams, marker: marker, budget: budget, attempts: 1)
        defer { controller.stop() }
        let task = try pending(marker)
        XCTAssertEqual(task.archive?.since, 10)
        XCTAssertEqual(task.archive?.through, 100)
        XCTAssertEqual(task.archive?.liveObserved, 30)
        let bytes = try Data(contentsOf: marker)
        let missed = try file("d0/missed")
        let first = try file("d1/first")
        let trigger = try file("d1/trigger")
        let main = try XCTUnwrap(streams.live.first)
        controller.withStore { _ in streams.archive = 110 }
        let checks = streams.archiveReads
        for i in 1...100 {
            controller.retryDeferredReplay(at: task.end + Double(i) * 3600, calibrationDue: i > 24)
        }
        main.handler([done(150)])
        budget.updateLoad(.init(loadPerCPU: 4), now: 0)
        main.handler([event(first, 200)])
        eventually("ordinary events stay live") { controller.withStore { $0.lastEventID >= 200 } }
        for now: Double in [5, 20, 25, 40] { budget.updateLoad(.init(), now: now) }
        controller.retryDeferredReplay(at: task.end + 86_410, calibrationDue: true)
        _ = controller.currentStatus()
        XCTAssertEqual(streams.archiveReads, checks)
        XCTAssertTrue(streams.readers.isEmpty)
        XCTAssertEqual(try Data(contentsOf: marker), bytes)
        main.handler([event(trigger, 250)])
        eventually("only a new change can start the saved range") { streams.readers.count == 1 }
        let reader = streams.readers[0]
        XCTAssertEqual(reader.since, 10)
        reader.handler([event(missed, 50), done(110)])
        eventually("merged") { controller.currentStatus().eventQueueCaughtUp }
        XCTAssertNotNil(controller.currentStatus().pendingVerificationSince)
        try assertMatchesDisk(controller)
        try controller.saveSnapshot(to: outside.appendingPathComponent("result.shidx"))
        XCTAssertNil(controller.currentStatus().pendingVerificationSince)
        XCTAssertEqual(controller.currentStatus().recoveryCount, 1)
        let gaps = try XCTUnwrap(controller.withStore { $0.activity }).timelineRead(now: Date()).gaps
        XCTAssertFalse(gaps.isEmpty)
        XCTAssertTrue(gaps.allSatisfy { $0.replayVerifiedAt == nil })
    }

    func testDroppedExternalReaderNeedsAnotherRealChangeNotATimer() throws {
        let streams = Streams(), marker = outside.appendingPathComponent("pending")
        let controller = try delayedExternalLoss(streams, marker: marker)
        defer { controller.stop() }
        let main = try XCTUnwrap(streams.live.first)
        controller.withStore { _ in streams.archive = 150 }
        let missed = try file("d0/missed")
        main.handler([event(try file("d1/live"), 200)])
        eventually("reader") { streams.readers.count == 1 }
        let old = streams.readers[0]
        old.handler([loss(90)])
        eventually("reader paused") { controller.currentStatus().eventQueueCaughtUp && old.stopped }
        let checks = streams.archiveReads
        old.handler([done(100)])
        Thread.sleep(forTimeInterval: 0.12)
        XCTAssertEqual(streams.archiveReads, checks)
        XCTAssertEqual(streams.readers.count, 1)
        XCTAssertNotNil(try pending(marker).archive)
        main.handler([event(try file("d1/again"), 300)])
        eventually("fresh change") { streams.readers.count == 2 }
        let fresh = streams.readers[1]
        XCTAssertEqual(fresh.since, 10)
        fresh.handler([event(missed, 60), done(100)])
        eventually("merged") { controller.currentStatus().eventQueueCaughtUp }
        try controller.saveSnapshot(to: outside.appendingPathComponent("result.shidx"))
        XCTAssertNil(controller.currentStatus().pendingVerificationSince)
        try assertMatchesDisk(controller)
    }

    func testExternalWatchdogAndLateDeliveryDoNotProbeAnInactiveDisk() throws {
        let streams = Streams(), marker = outside.appendingPathComponent("pending")
        let observed = try file("existing")
        let controller = try delayedExternalLoss(streams, marker: marker)
        defer { controller.stop() }
        // Allow the ordinary one-second parent coalescing window to close
        // before simulating loss of activity on the outstanding reader.
        controller.lossReplayPolicy.maximumWait = 2.5
        let main = try XCTUnwrap(streams.live.first)
        let identity = try XCTUnwrap(RootIdentity.read(root.path))
        let journal = try XCTUnwrap(FSEventsWatcher.volumeUUID(for: root.path))
        let probes = OSAllocatedUnfairLock(initialState: 0)
        let bytes = try Data(contentsOf: marker)
        for attempt in 1...2 {
            controller.withStore { _ in streams.archive = 150 }
            // Separate reads caused by the live change from the watchdog.
            let flags = UInt32(kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemIsFile)
            main.handler([event(observed, UInt64(200 * attempt), flags)])
            eventually("live update applied") {
                let status = controller.currentStatus()
                return streams.readers.count == attempt && status.pendingEventCount == 0
                    && status.deferredEventCount == 0 && status.queuedDeepScanCount == 0
            }
            let reader = streams.readers[attempt - 1]
            XCTAssertFalse(reader.stopped)
            // Replace the activity window with an empty one, as on a new mount.
            controller.withStore { _ in
                controller.requiredVolume = identity.volumeUUID
                controller.readRoot = { _ in probes.withLock { $0 += 1 }; return identity }
                controller.readJournalID = { _ in probes.withLock { $0 += 1 }; return journal }
            }
            let count = probes.withLock { $0 }, checks = streams.archiveReads
            if attempt == 2 { reader.handler([done(100)]) }
            eventually("inactive reader stopped") { controller.currentStatus().eventQueueCaughtUp && reader.stopped }
            XCTAssertEqual(probes.withLock { $0 }, count)
            XCTAssertEqual(streams.archiveReads, checks)
            XCTAssertEqual(try Data(contentsOf: marker), bytes)
        }
    }

    func testFreshRegistrationAloneDoesNotExpandToAnOlderExternalArchive() throws {
        let streams = Streams(), marker = outside.appendingPathComponent("pending")
        let first = try delayedExternalLoss(streams, marker: marker, attempts: 0)
        let missed = try file("d0/missed")
        streams.live[0].handler([event(try file("d1/data"), 200)])
        eventually("newer live cursor") { first.withStore { $0.lastEventID == 200 } }
        let snapshot = outside.appendingPathComponent("before.shidx")
        try first.saveSnapshot(to: snapshot)
        first.stop()
        let next = Streams()
        next.clock = 300
        next.archive = 300
        let restored = makeController(next, store: try SnapshotStore().load(from: snapshot).store)
        restored.requiredVolume = try XCTUnwrap(RootIdentity.read(root.path)?.volumeUUID)
        restored.externalSettleDelay = 0.025
        restored.archiveRetryIntervals = [0]
        restored.configureDeferredVerification(at: marker)
        try restored.start()
        defer { restored.stop() }
        let primary = try XCTUnwrap(next.readers.first)
        restored.withStore { _ in next.archive = 400 }
        primary.handler([done(300)])
        eventually("mandatory startup tail") { next.readers.count == 2 }
        XCTAssertEqual(next.readers[1].since, 300)
        next.readers[1].handler([done(400)])
        eventually("startup drained") { restored.currentStatus().eventQueueCaughtUp }
        XCTAssertNotNil(restored.currentStatus().pendingVerificationSince)
        XCTAssertFalse(restored.allowsAutomaticDiskIO)
        primary.handler([event(try file("d1/trigger"), 500)])
        eventually("oldest origin on real activity") { next.readers.count == 3 }
        XCTAssertEqual(next.readers[2].since, 10)
        next.readers[2].handler([event(missed, 65), done(100)])
        eventually("saved range drained") { restored.currentStatus().eventQueueCaughtUp }
        try restored.saveSnapshot(to: snapshot)
        XCTAssertNil(restored.currentStatus().pendingVerificationSince)
        try assertMatchesDisk(restored)
    }

    func testSlowExternalArchiveKeepsLiveStreamAndDurableGap() throws {
        let streams = Streams()
        streams.archive = 10
        let controller = makeController(streams)
        controller.requiredVolume = try XCTUnwrap(RootIdentity.read(root.path)?.volumeUUID)
        controller.lossReplayPolicy.maximumWait = 0.06
        let marker = outside.appendingPathComponent("pending")
        controller.configureDeferredVerification(at: marker)
        try controller.start()
        defer { controller.stop() }
        let primary = try XCTUnwrap(streams.live.first)
        primary.handler([loss(100)])
        eventually("durably pending") { controller.currentStatus().pendingVerificationSince != nil }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertFalse(primary.stopped)
        let live = try file("after")
        primary.handler([event(live, 110)])
        eventually("still delivered") { controller.withStore { $0.record(at: live.path) != nil } }
        XCTAssertEqual(controller.currentStatus().recoveryCount, 1)
        XCTAssertTrue(streams.readers.isEmpty)
    }

    func testRejectedExternalHistoryStartsFreshLiveScan() throws {
        let streams = Streams()
        streams.readersStart = false
        let store = IndexStore(rootPath: root.path, records: try DirectoryScanner().scan(root: root.path).records,
                               lastEventID: 5)
        let controller = makeController(streams, store: store)
        controller.requiredVolume = try XCTUnwrap(RootIdentity.read(root.path)?.volumeUUID)
        _ = try file("offline")
        try controller.start()
        defer { controller.stop() }
        XCTAssertEqual(streams.live.count, 1)
        XCTAssertEqual(controller.currentStatus().recoveryCount, 1)
        try assertMatchesDisk(controller)
    }

    func testExternalBoundaryRechecksJournalAndRejectsReplacement() throws {
        let streams = Streams()
        streams.clock = 600
        streams.archive = 600
        let store = IndexStore(rootPath: root.path, records: try DirectoryScanner().scan(root: root.path).records,
                               lastEventID: 500)
        let controller = makeController(streams, store: store)
        controller.requiredVolume = try XCTUnwrap(RootIdentity.read(root.path)?.volumeUUID)
        controller.externalSettleDelay = 0.025
        let journal = OSAllocatedUnfairLock(initialState: try XCTUnwrap(FSEventsWatcher.volumeUUID(for: root.path)))
        controller.readJournalID = { _ in journal.withLock { $0 } }
        try controller.start()
        defer { controller.stop() }
        streams.archive = 800
        let primary = try XCTUnwrap(streams.readers.first)
        primary.handler([done(600)])
        eventually("boundary reader") { streams.readers.count == 2 }
        let tail = try XCTUnwrap(streams.readers.last)
        XCTAssertEqual(tail.since, 600)
        journal.withLock { $0 = "replacement" }
        _ = try file("only-on-disk")
        tail.handler([done(800)])
        eventually("rescan after replacement") { controller.currentStatus().recoveryCount == 1 }
        try assertMatchesDisk(controller)
    }

    func testLossDuringStartupHistoryStillCatchesUp() throws {
        for lossInTail in [true, false] {
            let streams = Streams()
            try makeDirectories(2)
            let store = IndexStore(rootPath: root.path, records: try DirectoryScanner().scan(root: root.path).records, lastEventID: 500)
            let controller = makeController(streams, store: store)
            streams.archive = 600
            try controller.start()
            let offline = try file("d0/offline-\(lossInTail)"), live = try file("d1/live-\(lossInTail)")
            XCTAssertEqual(streams.readers.map(\.since), [500])
            let main = streams.readers[0]
            if lossInTail {
                main.handler([done(600), event(live, 700)])
                streams.archive = 800
                eventually("tail") { streams.readers.count == 2 }
                XCTAssertEqual(streams.readers[1].since, 600)
                streams.readers[1].handler([loss(750)])
                eventually("replay") { streams.readers.count == 3 }
                XCTAssertEqual(streams.readers[2].since, 600)
            } else {
                streams.archive = 900
                main.handler([event(live, 700), loss(750)])
                eventually("replay") { streams.readers.count == 2 }
                XCTAssertEqual(streams.readers[1].since, 500)
                main.handler([done(600)])
            }
            XCTAssertFalse(controller.currentStatus().eventQueueCaughtUp)
            XCTAssertEqual(controller.withStore { $0.lastEventID }, 500)
            XCTAssertNil(controller.withStore { $0.record(at: offline.path) })
            streams.readers.last!.handler([event(offline, 650), done(800)])
            eventually("caught up") { controller.currentStatus().eventQueueCaughtUp }
            XCTAssertFalse(main.stopped)
            XCTAssertEqual(controller.currentStatus().recoveryCount, 0)
            XCTAssertEqual(controller.withStore { $0.lastEventID }, 700)
            try assertMatchesDisk(controller)
            controller.stop()
        }
    }

    func testLateLossFromAFinishedBoundaryCheckIsIgnored() throws {
        let streams = Streams()
        let store = IndexStore(rootPath: root.path, records: try DirectoryScanner().scan(root: root.path).records, lastEventID: 500)
        let controller = makeController(streams, store: store)
        streams.archive = 600
        try controller.start()
        defer { controller.stop() }
        streams.readers[0].handler([done(600), event(try file("live"), 700)])
        streams.archive = 800
        eventually("tail") { streams.readers.count == 2 }
        streams.readers[1].handler([done(800)])
        streams.readers[1].handler([loss(810)])
        eventually("caught up") { controller.currentStatus().eventQueueCaughtUp }
        settled(controller)
        XCTAssertTrue(controller.currentStatus().eventQueueCaughtUp)
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(streams.readers.count, 2, "The main stream already covers this loss")
        try assertMatchesDisk(controller)
    }

    func testReplayWithoutEventsCatchesUp() throws {
        for restored in [false, true] {
            let streams = Streams()
            let store = restored ? IndexStore(rootPath: root.path, records: try DirectoryScanner().scan(root: root.path).records,
                                              lastEventID: 500) : nil
            let controller = makeController(streams, store: store), first = restored ? 1 : 0
            try controller.start()
            (restored ? streams.readers[0] : streams.live[0]).handler([loss(750)])
            eventually("reader") { streams.readers.count == first + 1 }
            XCTAssertFalse(controller.currentStatus().eventQueueCaughtUp)
            let from = streams.readers[first].since
            streams.readers[first].handler([done(750)])
            eventually("caught up") { controller.currentStatus().isCaughtUp }
            XCTAssertEqual(controller.withStore { $0.lastEventID }, from)
            XCTAssertEqual(controller.currentStatus().recoveryCount, restored ? 0 : 1)
            controller.stop()
        }
    }

    /// Events queued before a stall still arrive right in front of the notice.
    func testHistoryGapStartsBeforeTheStall() throws {
        for repairable in [true, false] {
            let streams = Streams(), controller = makeController(streams), activity = SpaceActivity(root: root.path)
            controller.observeActivity(activity)
            controller.lossReplayPolicy.lookback = 2
            try controller.start()
            let first = try file("first-\(repairable)"), queued = try file("queued-\(repairable)")
            let before = Date()
            streams.live[0].handler([event(first, 100)])
            eventually("first event") { controller.withStore { $0.record(at: first.path) != nil } }
            let after = Date()
            Thread.sleep(forTimeInterval: 2.2)
            streams.live[0].handler([event(queued, 140)])
            streams.live[0].handler([repairable ? loss(150) : loss(150, UInt32(kFSEventStreamEventFlagKernelDropped))])
            if repairable {
                eventually("reader") { streams.readers.count == 1 }
                XCTAssertEqual(streams.readers[0].since, 95)
                streams.readers[0].handler([done(150)])
            } else {
                eventually("full scan") { controller.currentStatus().recoveryCount == 2 }
            }
            eventually("caught up") { controller.currentStatus().eventQueueCaughtUp }
            let gaps = activity.chartHistory(directory: root.path, now: Date()).gaps
            XCTAssertEqual(gaps.count, 1)
            let start = try XCTUnwrap(gaps.first).lowerBound
            XCTAssertTrue((before...after).contains(start), "\(repairable) \(start.timeIntervalSince(before))")
            controller.stop()
        }
    }

    /// The system can replace its journal while the service runs. The new one
    /// cannot repair the old cursor, neither now nor after a restart.
    func testReplacedJournalLeadsToAScan() throws {
        for restarted in [false, true] {
            let streams = Streams(), controller = makeController(streams)
            let journal = OSAllocatedUnfairLock<String?>(initialState: "old")
            controller.readJournalID = { _ in journal.withLock { $0 } }
            let folder = restarted ? "restarted" : "running"
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
            try controller.start()
            let first = try file("first-\(folder)")
            streams.live[0].handler([event(first, 100)])
            eventually("first event") { controller.withStore { $0.lastEventID } == 100 }
            _ = try file(folder + "/missed")
            journal.withLock { $0 = "new" }
            if restarted {
                let checkpoint = outside.appendingPathComponent("index.shidx")
                controller.stop()
                try controller.saveSnapshot(to: checkpoint)
                let saved = try SnapshotStore().load(from: checkpoint, expectedRoot: root.path)
                XCTAssertEqual(saved.lastEventID, 100)
                XCTAssertEqual(saved.fsEventsUUID, "old", "The cursor belongs to the old journal")
            } else {
                streams.archive = 200
                streams.live[0].handler([unconfirmed(after: 100), loss(150)])
                eventually("full scan") { controller.currentStatus().recoveryCount == 2 }
                eventually("caught up") { controller.currentStatus().isCaughtUp }
                XCTAssertTrue(streams.readers.isEmpty)
                try assertMatchesDisk(controller)
                let checkpoint = outside.appendingPathComponent("scanned.shidx")
                try controller.saveSnapshot(to: checkpoint)
                XCTAssertEqual(try SnapshotStore().load(from: checkpoint, expectedRoot: root.path).fsEventsUUID, "new")
                controller.stop()
            }
        }
    }

    func testProbeResumesWithoutAnotherFileEvent() throws {
        let streams = Streams(), controller = makeController(streams)
        let activity = SpaceActivity(root: root.path)
        controller.observeActivity(activity)
        controller.deliveryFile = outside.appendingPathComponent("check")
        try controller.start()
        defer { controller.stop() }
        let item = try file("before")
        streams.live[0].handler([event(item, 100)])
        eventually("idle") { controller.currentStatus().eventQueueCaughtUp && controller.withStore { $0.lastEventID } == 100 }
        streams.live[0].handler([unconfirmed(after: 100)])
        eventually("missing") { controller.currentStatus().lastLostDeliveryDate != nil }
        let first = try XCTUnwrap(controller.currentStatus().lastLostDeliveryDate)
        streams.live[0].handler([loss(200, FileSystemEvent.unconfirmedFlag | FileSystemEvent.resumedFlag)])
        eventually("confirmed") { controller.currentStatus().lastLostDeliveryDate != first }
        let end = try XCTUnwrap(controller.currentStatus().lastLostDeliveryDate)
        XCTAssertEqual(activity.timelineRead(now: end + 3600).gaps.last?.end, end)
        XCTAssertEqual(controller.withStore { $0.lastEventID }, 100)
        XCTAssertTrue(streams.readers.isEmpty)
    }

    func testUnconfirmedLossStartsAtTheLastConfirmedEvent() throws {
        for lost in [false, true] {
            let streams = Streams(), controller = makeController(streams), activity = SpaceActivity(root: root.path)
            controller.observeActivity(activity)
            controller.lossReplayPolicy.lookback = 1
            controller.deliveryFile = outside.appendingPathComponent("check")
            try controller.start()
            XCTAssertEqual(streams.live[0].checked, controller.deliveryFile)
            let names = try (0..<2).map { try file("\(lost)-\($0)") }
            let before = Date()
            streams.live[0].handler([event(names[0], 100)])
            eventually("first event") { controller.withStore { $0.lastEventID } == 100 }
            let after = Date()
            Thread.sleep(forTimeInterval: 1.1)
            streams.live[0].handler([event(names[1], 200)])
            eventually("second event") { controller.withStore { $0.lastEventID } == 200 }
            Thread.sleep(forTimeInterval: 1.1)
            streams.archive = 300
            streams.live[0].handler([unconfirmed(after: 150)] + (lost ? [] : [loss(280)]))
            if lost {
                eventually("noted") { controller.currentStatus().lastLostDeliveryDate != nil }
                streams.live[0].handler([event(names[1], 210)])
                eventually("later event") { controller.withStore { $0.lastEventID } == 210 }
                XCTAssertTrue(streams.readers.isEmpty)
            } else {
                eventually("reader") { streams.readers.count == 1 }
                XCTAssertEqual(streams.readers[0].since, 95)
                XCTAssertNil(streams.readers[0].checked, "A reader ends by itself")
                // The new stream is quiet, so the range has to end where it was opened.
                streams.readers[0].handler([event(names[1], 270)])
                Thread.sleep(forTimeInterval: 0.1)
                XCTAssertFalse(streams.readers[0].stopped)
                streams.readers[0].handler([event(names[1], 290)])
                eventually("end of the range") { streams.readers[0].stopped }
                XCTAssertNil(controller.currentStatus().lastLostDeliveryDate)
            }
            eventually("caught up") { controller.currentStatus().isCaughtUp }
            XCTAssertEqual(controller.currentStatus().recoveryCount, 1, "Only the initial scan")
            let gaps = activity.chartHistory(directory: root.path, now: Date()).gaps
            XCTAssertEqual(gaps.count, 1)
            let start = try XCTUnwrap(gaps.first).lowerBound
            XCTAssertTrue((before...after).contains(start), "\(lost) \(start.timeIntervalSince(before))")
            controller.stop()
        }
    }

    func testLossDuringCalibrationKeepsTheCalibration() throws {
        let streams = Streams()
        let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var blocking = false
        var scanner = DirectoryScanner()
        scanner.scanFinishedObserver = {
            guard lock.withLock({ blocking }) else { return }
            started.signal()
            _ = release.wait(timeout: .now() + 10)
        }
        let controller = makeController(streams, scanner: scanner), transfer = UncheckedTransfer(controller)
        try makeDirectories(1)
        try controller.start()
        defer { controller.stop() }
        lock.withLock { blocking = true }
        let finished = expectation(description: "calibration")
        DispatchQueue.global().async {
            XCTAssertTrue(transfer.value.calibrateFully())
            finished.fulfill()
        }
        XCTAssertEqual(started.wait(timeout: .now() + 10), .success)
        lock.withLock { blocking = false }
        let missed = try file("d0/missed")
        streams.live[0].handler([loss(50)])
        eventually("reader") { streams.readers.count == 1 }
        streams.readers[0].handler([event(missed, 40), done(50)])
        release.signal()
        wait(for: [finished], timeout: 10)
        eventually("caught up") { controller.currentStatus().eventQueueCaughtUp }
        XCTAssertEqual(streams.live.count, 1)
        XCTAssertNotNil(controller.withStore { $0.record(at: missed.path) })
        try assertMatchesDisk(controller)
    }

    /// The last batch can overflow the queue while a processing turn is pending.
    func testReplayEndingWithAnOverflowStillCatchesUp() throws {
        let streams = Streams(), controller = makeController(streams)
        try makeDirectories(1)
        try controller.start()
        defer { controller.stop() }
        streams.live[0].handler([loss(50)])
        eventually("reader") { streams.readers.count == 1 }
        let flags = UInt32(kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemIsDir)
        let gone = (0..<4_300).map { event(root.appendingPathComponent("d0/gone-\($0)"), 20, flags) }
        controller.withStore { _ in
            streams.readers[0].handler(Array(gone.prefix(100)))
            streams.readers[0].handler(Array(gone.dropFirst(100)) + [done(50)])
        }
        eventually("caught up") { controller.currentStatus().eventQueueCaughtUp }
    }

    func testJournalThatNeverReachesTheLossFallsBackToAFullScan() throws {
        for readerHangs in [false, true] {
            let streams = Streams(), controller = makeController(streams)
            streams.archive = readerHangs ? 1_000 : 0
            controller.lossReplayPolicy.maximumWait = 0.2
            try controller.start()
            _ = try file("missed-\(readerHangs)")
            streams.live[0].handler([loss(50)])
            eventually("full scan") { controller.currentStatus().recoveryCount == 2 && controller.currentStatus().eventQueueCaughtUp }
            XCTAssertEqual(streams.readers.count, readerHangs ? 1 : 0)
            try assertMatchesDisk(controller)
            controller.stop()
        }
    }

    func testLossDuringFullScanKeepsTheScan() throws {
        let streams = Streams()
        let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        var scanner = DirectoryScanner()
        scanner.scanFinishedObserver = {
            started.signal()
            _ = release.wait(timeout: .now() + 10)
        }
        let controller = makeController(streams, scanner: scanner), transfer = UncheckedTransfer(controller)
        let opened = expectation(description: "start")
        DispatchQueue.global().async {
            do { try transfer.value.start() } catch { XCTFail("\(error)") }
            opened.fulfill()
        }
        XCTAssertEqual(started.wait(timeout: .now() + 10), .success)
        let missed = try file("missed")
        streams.live[0].handler([loss(50)])
        eventually("reader") { streams.readers.count == 1 }
        XCTAssertEqual(streams.readers[0].since, 10, "Nothing was delivered, so read from registration")
        release.signal()
        wait(for: [opened], timeout: 10)
        XCTAssertEqual(controller.currentStatus().recoveryCount, 1)
        XCTAssertFalse(controller.currentStatus().eventQueueCaughtUp)
        streams.readers[0].handler([event(missed, 40), done(50)])
        eventually("caught up") { controller.currentStatus().eventQueueCaughtUp }
        XCTAssertEqual(controller.currentStatus().recoveryCount, 1)
        XCTAssertEqual(streams.live.count, 1)
        try assertMatchesDisk(controller)
        controller.stop()
    }

    func testKernelLossEndsTheReplayWithAFullScan() throws {
        let streams = Streams(), controller = makeController(streams)
        try controller.start()
        defer { controller.stop() }
        _ = try file("missed")
        streams.live[0].handler([loss(50)])
        eventually("reader") { streams.readers.count == 1 }
        streams.live[0].handler([loss(60, UInt32(kFSEventStreamEventFlagKernelDropped))])
        eventually("full scan") { controller.currentStatus().recoveryCount == 2 && controller.currentStatus().eventQueueCaughtUp }
        XCTAssertTrue(streams.readers[0].stopped)
        XCTAssertEqual(streams.live.count, 2)
        try assertMatchesDisk(controller)
        streams.readers[0].handler([loss(70)])
        XCTAssertTrue(controller.currentStatus().eventQueueCaughtUp)
        XCTAssertEqual(streams.live.count, 2, "A stopped reader cannot start another recovery")
    }

    func testReplayWithoutProgressFallsBackToAFullScan() throws {
        for unreadable in [false, true] {
            let streams = Streams(), controller = makeController(streams)
            streams.readersStart = !unreadable
            try controller.start()
            _ = try file("missed-\(unreadable)")
            streams.live[0].handler([loss(50)])
            for attempt in 1...3 {
                eventually("attempt \(attempt)") { streams.readers.count >= attempt }
                if !unreadable { streams.readers[attempt - 1].handler([loss(40)]) }
            }
            eventually("full scan") { controller.currentStatus().recoveryCount == 2 && controller.currentStatus().eventQueueCaughtUp }
            XCTAssertEqual(streams.readers.count, 3)
            try assertMatchesDisk(controller)
            controller.stop()
        }
    }

    func testStopDuringReplayResumesInFrontOfTheLoss() throws {
        let streams = Streams(), controller = makeController(streams)
        streams.archive = 0
        let checkpoint = outside.appendingPathComponent("index.shidx")
        try controller.start()
        try controller.saveSnapshot(to: checkpoint)
        let first = try file("first")
        _ = try file("missed")
        streams.live[0].handler([event(first, 100)])
        eventually("first event") { controller.withStore { $0.lastEventID } == 100 }
        streams.live[0].handler([loss(150)])
        eventually("replay") { !controller.currentStatus().eventQueueCaughtUp }
        try controller.stopForTermination()
        XCTAssertEqual(try SnapshotStore().load(from: checkpoint, expectedRoot: root.path).lastEventID, 95)
    }

    func testUnprovenJournalStillScansTheWholeRoot() throws {
        let streams = Streams()
        let controller = IndexController(
            rootPath: root.path, store: nil, savedFSEventsUUID: nil, scanner: DirectoryScanner(), snapshotStore: SnapshotStore(),
            excludedPaths: [], latency: 0.01, diagnostics: nil, eventClock: { 10 },
            watcherFactory: { _, since, _, handler in streams.make(since, handler) })
        try controller.start()
        defer { controller.stop() }
        _ = try file("missed")
        streams.live[0].handler([loss(50)])
        eventually("full scan") { controller.currentStatus().recoveryCount == 2 && controller.currentStatus().eventQueueCaughtUp }
        XCTAssertTrue(streams.readers.isEmpty)
        try assertMatchesDisk(controller)
    }

    /// Makes macOS drop notifications for one real startup-volume stream while
    /// files keep changing. Set `SPACE_HELPER_LOSS_STRESS=1`; takes a minute.
    func testRealLossUnderContinuousWritesNeedsNoRescan() throws {
        guard ProcessInfo.processInfo.environment["SPACE_HELPER_LOSS_STRESS"] == "1" else { throw XCTSkip("Opt-in stress test") }
        let manager = FileManager.default
        for n in 0..<40 { try manager.createDirectory(at: root.appendingPathComponent("d\(n)"), withIntermediateDirectories: true) }
        let lock = NSLock()
        var stalls = [2.0, 20.0], losses = 0, writing = true, readers = 0
        var live = [String: UInt32](), replayed = [String: UInt32](), operations = [(path: String, flag: UInt32)]()
        let began = ProcessInfo.processInfo.systemUptime
        let recorder = try DiagnosticsRecorder(url: outside.appendingPathComponent("log.jsonl"))
        let controller = IndexController(
            rootPath: root.path, store: nil, savedFSEventsUUID: nil, scanner: DirectoryScanner(), snapshotStore: SnapshotStore(),
            excludedPaths: [], latency: 0.2, diagnostics: recorder,
            eventClock: { FSEventsWatcher.currentEventID(for: "/") }, archivedEventClock: { FSEventsWatcher.currentEventID(for: "/") },
            watcherFactory: { _, since, latency, handler in
                if since != sinceNow { lock.withLock { readers += 1 } }
                return FSEventsWatcher(paths: ["/"], sinceWhen: since, latency: latency) { events in
                    handler(events)
                    guard since == sinceNow else { return }
                    let pause = lock.withLock { () -> Bool in
                        for event in events { live[event.path, default: 0] |= event.flags }
                        losses += events.filter { $0.uncertaintyFlags != 0 }.count
                        guard let next = stalls.first, ProcessInfo.processInfo.systemUptime - began > next else { return false }
                        stalls.removeFirst()
                        return true
                    }
                    if pause { Thread.sleep(forTimeInterval: 12) }
                }
            })
        controller.lossReplayObserver = { events in
            lock.withLock { for event in events { replayed[event.path, default: 0] |= event.flags } }
        }
        let activity = SpaceActivity(root: root.path)
        controller.observeActivity(activity)
        try controller.start()
        defer { controller.stop() }
        let baseline = controller.withStore { $0.totals(at: root.path)!.allocatedSize }
        let finished = expectation(description: "writer"), base = root!
        DispatchQueue.global(qos: .userInitiated).async {
            var n = 0
            func note(_ url: URL, _ flag: Int) { lock.withLock { operations.append((url.path, UInt32(flag))) } }
            while lock.withLock({ writing }) {
                for _ in 0..<50 {
                    let path = base.appendingPathComponent("d\(n % 40)/f\(n)")
                    try? Data(repeating: 7, count: n % 3 * 4_096).write(to: path)
                    note(path, kFSEventStreamEventFlagItemCreated)
                    if n >= 1_000 {
                        let old = n - 1_000, source = base.appendingPathComponent("d\(old % 40)/f\(old)")
                        if old % 5 == 0 {
                            let target = base.appendingPathComponent("d\((old + 1) % 40)/r\(old)")
                            try? manager.moveItem(at: source, to: target)
                            note(source, kFSEventStreamEventFlagItemRenamed)
                            note(target, kFSEventStreamEventFlagItemRenamed)
                        } else if old % 5 != 1 {
                            try? manager.removeItem(at: source)
                            note(source, kFSEventStreamEventFlagItemRemoved)
                        }
                    }
                    n += 1
                }
                Thread.sleep(forTimeInterval: 0.04)
            }
            finished.fulfill()
        }
        Thread.sleep(forTimeInterval: 38)
        lock.withLock { writing = false }
        wait(for: [finished], timeout: 5)
        let deadline = Date() + 60
        while Date() < deadline, !controller.currentStatus().eventQueueCaughtUp { Thread.sleep(forTimeInterval: 0.1) }
        Thread.sleep(forTimeInterval: 2)
        while Date() < deadline, !controller.currentStatus().eventQueueCaughtUp { Thread.sleep(forTimeInterval: 0.1) }
        recorder.flush()
        let log = try String(contentsOf: recorder.url, encoding: .utf8).split(separator: "\n").filter { $0.contains("loss_replay") }
        print("LOSS_STRESS losses \(lock.withLock { losses }) readers \(lock.withLock { readers }) records \(controller.withStore { $0.recordCount })")
        log.forEach { print("LOSS_STRESS", $0) }
        XCTAssertGreaterThan(lock.withLock { losses }, 0, "macOS did not drop anything")
        // Listing a busy parent can hide a missed file, so check every operation
        // against the notifications that reached the index.
        let (missedLive, missed) = lock.withLock { () -> (Int, Int) in
            func key(_ path: String) -> String { PathRules.canonicalEventPath(path, under: "/") }
            let first = Dictionary(live.map { (key($0.key), $0.value) }, uniquingKeysWith: |)
            let second = Dictionary(replayed.map { (key($0.key), $0.value) }, uniquingKeysWith: |)
            let lost = operations.filter { first[key($0.path), default: 0] & $0.flag == 0 }
            return (lost.count, lost.filter { second[key($0.path), default: 0] & $0.flag == 0 }.count)
        }
        print("LOSS_STRESS operations \(lock.withLock { operations.count }) missed live \(missedLive) missed after replay \(missed)")
        XCTAssertGreaterThan(missedLive, 0)
        XCTAssertEqual(missed, 0)
        XCTAssertTrue(controller.currentStatus().eventQueueCaughtUp)
        XCTAssertEqual(controller.currentStatus().recoveryCount, 1, "Only the initial scan")
        try assertMatchesDisk(controller)
        XCTAssertEqual(activity.report(directory: root.path, interval: 604_800).net,
                       controller.withStore { $0.totals(at: root.path)!.allocatedSize } - baseline)
    }
}
