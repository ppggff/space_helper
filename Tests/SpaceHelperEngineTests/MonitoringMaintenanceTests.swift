import os
import CoreServices
import Foundation
import XCTest
@testable import SpaceHelperCore
@testable import SpaceHelperEngine

@MainActor
final class MonitoringMaintenanceTests: XCTestCase {
    func testWakeGraceAndFileOwnership() {
        var grace = WakeGrace()
        let now = Date()
        grace.observe(wall: now, uptime: 1, primary: false)
        grace.observe(wall: now + 100, uptime: 2, primary: false)
        XCTAssertTrue(grace.holding(uptime: 25))
        XCTAssertFalse(grace.holding(uptime: 32))
        XCTAssertTrue(files.removalFiles.contains(files.verification))
        XCTAssertEqual(Set(files.removalFiles).count, files.removalFiles.count)
        XCTAssertFalse(files.removalFiles.contains(URL(fileURLWithPath: root)))
        XCTAssertTrue(MaintenancePower.State(onBattery: true, lowPower: false, hot: false).conserve)
        XCTAssertFalse(MaintenancePower.State(onBattery: false, lowPower: false, hot: false).conserve)
    }

    private let queue = DispatchQueue(label: "maintenance-tests")
    private var base: URL!
    private var root: String { base.appendingPathComponent("input").path }
    private var files: MonitoringFiles { MonitoringFiles(snapshot: base.appendingPathComponent("state/location.shidx")) }

    override func setUp() async throws {
        base = URL(fileURLWithPath: "/private/tmp/maintenance-\(UUID())")
        try FileManager.default.createDirectory(atPath: root + "/folder", withIntermediateDirectories: true)
        try Data(repeating: 1, count: 8192).write(to: URL(fileURLWithPath: root + "/folder/seed"))
    }

    override func tearDown() async throws { try FileManager.default.removeItem(at: base) }

    private func make(journal: CalibrationJournal = .init(), interval: TimeInterval = 259_200) -> MonitoringMaintenance {
        let session = try! MonitoringSession(root: root, files: files, activity: SpaceActivity(root: root), writer: .init(),
                                        exclusions: files.exclusions(root: root, configured: [], recorder: nil),
                                        scopeExclusions: [])
        return MonitoringMaintenance(session: session, root: root, journal: journal, calibrationInterval: interval,
                                     lowIOCalibration: false, historyQueue: queue)
    }

    private func settle(_ maintenance: MonitoringMaintenance) async throws {
        for _ in 0..<500 where maintenance.isSavingHistory { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(maintenance.isSavingHistory)
    }

    private func idle(lastCalibration: Date?) -> MonitoringStatus {
        var status = MonitoringStatus()
        status.isWatching = true
        status.isCaughtUp = true
        status.eventQueueCaughtUp = true
        status.lastCalibrationDate = lastCalibration
        return status
    }

    func testDeferredIdlePackingRearmsWithoutResettingAnotherCursor() {
        var policy = IndexIdlePolicy()
        var status = idle(lastCalibration: nil)
        XCTAssertFalse(policy.shouldTrim(status, uptime: 0))
        XCTAssertTrue(policy.shouldTrim(status, uptime: 120))
        policy.retryAfterDeferral(cursor: status.processedEventID, uptime: 125)
        XCTAssertFalse(policy.shouldTrim(status, uptime: 244))
        XCTAssertTrue(policy.shouldTrim(status, uptime: 245))
        let old = status.processedEventID
        status.processedEventID += 1
        XCTAssertFalse(policy.shouldTrim(status, uptime: 246))
        XCTAssertTrue(policy.shouldTrim(status, uptime: 366))
        policy.retryAfterDeferral(cursor: old, uptime: 370)
        XCTAssertFalse(policy.shouldTrim(status, uptime: 600))
    }

    func testOnlyTrimOncePerIdlePeriodAndBackOffAutomaticWork() {
        var policy = IndexIdlePolicy(), pacing = CalibrationPacing()
        var status = idle(lastCalibration: nil)
        XCTAssertFalse(policy.shouldTrim(status, uptime: 0))
        XCTAssertTrue(policy.shouldTrim(status, uptime: 120))
        XCTAssertFalse(policy.shouldTrim(status, uptime: 250))
        status.processedEventID += 1
        XCTAssertFalse(policy.shouldTrim(status, uptime: 251))
        XCTAssertTrue(policy.shouldTrim(status, uptime: 371))
        status.pendingEventCount = 300
        XCTAssertEqual(pacing.next(status, constrained: false, uptime: 0).wait, 1)
        XCTAssertEqual(pacing.next(status, constrained: false, uptime: 15).limit, 10_000)
        status.pendingEventCount = 0
        XCTAssertEqual(pacing.next(status, constrained: false, uptime: 20).limit, 10_000)
        XCTAssertNil(pacing.next(status, constrained: false, uptime: 50).limit)
        XCTAssertEqual(pacing.next(status, constrained: true, uptime: 51).limit, 10_000)
    }

    private func isFull(_ scope: CalibrationScope?) -> Bool {
        if case .full? = scope { true } else { false }
    }

    func testFinishWithdrawsWaitingArchiveAndCalibrationWithoutNeedingTheWriter() async throws {
        let maintenance = make()
        let budget = maintenance.session.controller.workBudget
        let writer = try await budget.acquire(.checkpoint)
        defer { withExtendedLifetime(writer) {} }
        maintenance.saveHistoryIfDue(revision: 1, now: Date())
        let task = Task { await maintenance.calibrate(.full) }
        for _ in 0..<500 where budget.counts.queued < 2 {
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertEqual(budget.counts.queued, 2)
        XCTAssertTrue(maintenance.isSavingHistory)
        let journal = maintenance.finish()
        let result = await task.value
        XCTAssertNil(result)
        XCTAssertNil(journal.pass)
        XCTAssertFalse(maintenance.isSavingHistory)
        XCTAssertFalse(maintenance.isCalibrating)
        XCTAssertEqual(budget.counts.queued, 0)
        try maintenance.session.close(calibration: journal)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.history.path))
    }

    // Creation events from the fixture can arrive just after startup.
    // Use the snapshot that satisfied the predicate. Sampling again can
    // land in a different queue turn, with a deferred parent outstanding.
    private func readySnapshot(_ controller: IndexController) async throws -> MonitoringStatus {
        for _ in 0..<500 {
            let status = controller.currentStatus()
            if status.readyForAutomaticCalibration { return status }
            try await Task.sleep(for: .milliseconds(10))
        }
        let status = controller.currentStatus()
        XCTAssertTrue(status.readyForAutomaticCalibration, "Watcher did not settle before calibration")
        return status
    }

    func testScopedRepairHonorsAutomaticSettingAndPreservesFullDeadline() async throws {
        let now = Date()
        var journal = CalibrationJournal()
        journal.schedule(now + 86_400, baseDays: 3)
        let maintenance = make(journal: journal)
        let controller = maintenance.session.controller
        try maintenance.session.start()
        defer { try? maintenance.session.close(calibration: maintenance.finish()) }
        let count = controller.currentStatus().recoveryCount
        let flags = UInt32(kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagMustScanSubDirs)
        controller.process([FileSystemEvent(path: root + "/folder", flags: flags, eventID: 101)])
        let status = try await readySnapshot(controller)
        XCTAssertNotNil(status.pendingVerificationSince)
        maintenance.observe(status)
        let deadline = maintenance.journal.nextFullCalibrationDate
        maintenance.calibrationInterval = .infinity
        let off = await maintenance.dueCalibration(status: status, allocated: 8192, now: Date())
        XCTAssertNil(off)
        maintenance.calibrationInterval = 259_200
        // Admission rechecks the live queue on a worker. If an event beat
        // that worker, the hint remains pending for the next maintenance tick.
        var scope: CalibrationScope?
        let enabledAt = Date()
        for tick in 0..<4 {
            let current = try await readySnapshot(controller)
            let date = enabledAt + Double(tick) * LocalRepairHints.minimumInterval
            scope = await maintenance.dueCalibration(status: current, allocated: 8192, now: date)
            if scope != nil { break }
        }
        guard case .directory(let path) = scope else { return XCTFail("Expected a local repair") }
        XCTAssertEqual(path, root + "/folder")
        let check = await maintenance.calibrate(.directory(path), automatic: true)
        XCTAssertNotNil(check?.calibration)
        XCTAssertEqual(controller.currentStatus().recoveryCount, count)
        XCTAssertNotNil(controller.currentStatus().pendingVerificationSince)
        XCTAssertEqual(maintenance.journal.nextFullCalibrationDate, deadline)
        let again = await maintenance.dueCalibration(status: controller.currentStatus(), allocated: 8192, now: Date())
        XCTAssertNil(again)
    }

    func testDelayedArchiveDoesNotAdvanceScheduledCalibration() async {
        let now = Date(), due = now + 3 * 86_400
        var journal = CalibrationJournal()
        journal.schedule(due, baseDays: 3)
        let maintenance = make(journal: journal)
        var status = idle(lastCalibration: now)
        status.pendingVerificationSince = now
        status.isCaughtUp = false
        maintenance.observe(status)
        XCTAssertEqual(maintenance.journal.nextFullCalibrationDate, due)
        let early = await maintenance.dueCalibration(status: status, allocated: 0, now: now + 601)
        XCTAssertFalse(isFull(early))
        let regular = await maintenance.dueCalibration(status: status, allocated: 0, now: due)
        XCTAssertTrue(isFull(regular))
    }

    func testLostEventsBringTheFullCalibrationForward() async throws {
        let now = Date(), day = 86_400.0
        var journal = CalibrationJournal()
        journal.schedule(now + 3 * day, baseDays: 3)
        let maintenance = make(journal: journal)
        var status = idle(lastCalibration: now)
        maintenance.observe(status)
        XCTAssertEqual(maintenance.journal.nextFullCalibrationDate, now + 3 * day)
        for loss in [now, now + 60] {
            status.lastLostDeliveryDate = loss
            maintenance.observe(status)
            maintenance.observe(status)
            XCTAssertEqual(maintenance.journal.nextFullCalibrationDate, loss + 600, "Wait until the losses have stopped")
        }
        let early = await maintenance.dueCalibration(status: status, allocated: 0, now: now + 659)
        XCTAssertFalse(isFull(early))
        let due = await maintenance.dueCalibration(status: status, allocated: 0, now: now + 660)
        XCTAssertTrue(isFull(due))

        journal.schedule(now + 60, baseDays: 3)
        journal.scheduleRecheck(afterLoss: now)
        XCTAssertEqual(journal.nextFullCalibrationDate, now + 60, "An earlier scan was delayed")

        journal.schedule(now + 3600, baseDays: 3)
        for minute in 0..<120 { journal.scheduleRecheck(afterLoss: now + Double(minute) * 60) }
        XCTAssertEqual(journal.nextFullCalibrationDate, now + 3600, "Repeated losses delayed the planned scan")
        let saved = try JSONDecoder().decode(CalibrationJournal.self, from: JSONEncoder().encode(journal))
        XCTAssertEqual(saved.lossDate, now + 119 * 60, "A scan that continues after a restart needs it")
    }

    func testHistorySavesAreSpacedAndRetried() async throws {
        let maintenance = make(), now = Date()
        maintenance.saveHistoryIfDue(revision: 1, now: now)
        XCTAssertTrue(maintenance.isSavingHistory)
        try await settle(maintenance)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.history.path))

        try maintenance.session.start()
        defer { try? maintenance.session.close(calibration: maintenance.journal) }
        maintenance.saveHistoryIfDue(revision: 1, now: now + 59)
        XCTAssertFalse(maintenance.isSavingHistory, "A failed save retried early")
        maintenance.saveHistoryIfDue(revision: 1, now: now + 60)
        XCTAssertTrue(maintenance.isSavingHistory, "A failed save was forgotten")
        try await settle(maintenance)
        XCTAssertTrue(FileManager.default.fileExists(atPath: files.history.path))

        maintenance.saveHistoryIfDue(revision: 1, now: now + 600)
        XCTAssertFalse(maintenance.isSavingHistory, "Unchanged history was saved again")
        maintenance.saveHistoryIfDue(revision: 2, now: now + 600)
        XCTAssertTrue(maintenance.isSavingHistory)
        try await settle(maintenance)
    }

    func testClearingHistoryLeavesNothingToSave() async throws {
        let maintenance = make(), now = Date()
        try maintenance.session.start()
        defer { try? maintenance.session.close(calibration: maintenance.journal) }
        let before = maintenance.session.activity.persistenceRevision
        queue.suspend()
        maintenance.saveHistoryIfDue(revision: .max, now: now)
        maintenance.clearHistory(now: now)
        let cleared = maintenance.session.activity.persistenceRevision
        queue.resume()
        try await settle(maintenance)
        XCTAssertGreaterThan(cleared, before)
        for revision in [before, cleared] {
            maintenance.saveHistoryIfDue(revision: revision, now: now + 600)
            XCTAssertFalse(maintenance.isSavingHistory)
        }
        maintenance.saveHistoryIfDue(revision: cleared + 1, now: now + 600)
        XCTAssertTrue(maintenance.isSavingHistory, "A save fenced by the clear hid later changes")
        try await settle(maintenance)
    }

    func testDueCalibration() async throws {
        let now = Date(), recent = now.addingTimeInterval(-3600)
        let fresh = make()
        let first = await fresh.dueCalibration(status: idle(lastCalibration: recent), allocated: 1, now: now)
        XCTAssertFalse(isFull(first), "A recent scan triggered another full scan")
        XCTAssertEqual(fresh.journal.lastFullCalibrationDate, recent)

        let old = now.addingTimeInterval(-4 * 86_400)
        let overdue = make()
        var busy = idle(lastCalibration: old)
        busy.pendingEventCount = 1
        let waiting = await overdue.dueCalibration(status: busy, allocated: 1, now: now)
        XCTAssertNil(waiting)
        let due = await overdue.dueCalibration(status: idle(lastCalibration: old), allocated: 1, now: now)
        XCTAssertTrue(isFull(due))

        let manual = make(interval: .infinity)
        let never = await manual.dueCalibration(status: idle(lastCalibration: old), allocated: 1, now: now)
        XCTAssertNil(never)

        _ = overdue.finish()
        let closed = await overdue.dueCalibration(status: idle(lastCalibration: old), allocated: 1, now: now)
        XCTAssertNil(closed)
    }

    func testChangedIntervalReschedulesFromLastScan() {
        let day = 86_400.0, start = Date()
        var journal = CalibrationJournal()
        XCTAssertFalse(journal.applyBaseDays(1), "An unscheduled location gained a date")
        journal.recordFull(allocated: 1, deviation: 0, baseDays: 7, date: start)
        XCTAssertTrue(journal.applyBaseDays(1))
        XCTAssertEqual(journal.nextFullCalibrationDate, start + day)
        XCTAssertFalse(journal.applyBaseDays(1))
        XCTAssertTrue(journal.applyBaseDays(5))
        XCTAssertEqual(journal.nextFullCalibrationDate, start + 5 * day)

        journal.recordFull(allocated: 1, deviation: 0, baseDays: 3, date: start)
        XCTAssertFalse(journal.applyBaseDays(3), "An unchanged setting discarded the adaptive interval")
        XCTAssertEqual(journal.nextFullCalibrationDate, start + 6 * day)

        XCTAssertTrue(journal.applyBaseDays(4))
        XCTAssertEqual(journal.nextFullCalibrationDate, start + 6 * day, "A longer interval brought the scan forward")
        XCTAssertTrue(journal.applyBaseDays(3))
        XCTAssertEqual(journal.nextFullCalibrationDate, start + 3 * day)

        journal.recordFull(allocated: 200_000_000, deviation: 199_999_999, baseDays: 6, date: start)
        XCTAssertEqual(journal.nextFullCalibrationDate, start + 3 * day)
        XCTAssertTrue(journal.applyBaseDays(5))
        XCTAssertEqual(journal.nextFullCalibrationDate, start + 3 * day, "A shorter interval delayed the scan")

        journal.recordPartial(date: start + day, baseDays: 3)
        XCTAssertTrue(journal.applyBaseDays(2))
        XCTAssertEqual(journal.nextFullCalibrationDate, start + 3 * day)

        journal.scheduleRetry(after: start)
        XCTAssertFalse(journal.applyBaseDays(7), "A new interval displaced a retry")
        XCTAssertEqual(journal.nextFullCalibrationDate, start + 3600)
        journal.recordFull(allocated: 1, deviation: 0, baseDays: 1, date: start)
        XCTAssertTrue(journal.applyBaseDays(7))
        XCTAssertEqual(journal.nextFullCalibrationDate, start + 7 * day)

        var incomplete = MonitoringStatus()
        incomplete.hasIncompleteSubtrees = true
        var uncovered = CalibrationJournal()
        XCTAssertTrue(uncovered.restoreBaseline(status: incomplete, allocated: nil, interval: 7 * day, now: start))
        XCTAssertTrue(uncovered.applyBaseDays(1))
        XCTAssertEqual(uncovered.nextFullCalibrationDate, start + day)
    }

    func testIntervalChangedWhileStoppedAndOlderJournal() async throws {
        let day = 86_400.0, now = Date(), last = now - 2 * day
        var saved = CalibrationJournal()
        saved.recordFull(allocated: 1, deviation: 0, baseDays: 7, date: last)
        let reopened = make(journal: saved, interval: day)
        let due = await reopened.dueCalibration(status: idle(lastCalibration: last), allocated: 1, now: now)
        XCTAssertTrue(isFull(due))

        // An older journal has a date but no interval. Keep the date until the setting changes.
        let encoded = try JSONEncoder().encode(saved)
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNotNil(fields.removeValue(forKey: "scheduledBaseDays"))
        let older = try JSONDecoder().decode(CalibrationJournal.self, from: JSONSerialization.data(withJSONObject: fields))
        let upgraded = make(journal: older, interval: 3 * day)
        let kept = await upgraded.dueCalibration(status: idle(lastCalibration: last), allocated: 1, now: now)
        XCTAssertFalse(isFull(kept))
        XCTAssertEqual(upgraded.journal.nextFullCalibrationDate, last + 7 * day)
        upgraded.calibrationInterval = day
        XCTAssertEqual(upgraded.journal.nextFullCalibrationDate, last + day)
    }

    func testOlderJournalKeepsAPendingRetry() async throws {
        let day = 86_400.0, now = Date(), last = now - 2 * day
        for scanned in [false, true] {
            var saved = CalibrationJournal()
            if scanned { saved.recordFull(allocated: 1, deviation: 0, baseDays: 1, date: last) }
            saved.scheduleRetry(after: now - 60)
            var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
            fields.removeValue(forKey: "scheduledBaseDays")
            XCTAssertNotNil(fields.removeValue(forKey: "isRetry"))
            let older = try JSONDecoder().decode(CalibrationJournal.self, from: JSONSerialization.data(withJSONObject: fields))
            let upgraded = make(journal: older, interval: day), retry = try XCTUnwrap(saved.nextFullCalibrationDate)
            upgraded.calibrationInterval = 7 * day
            XCTAssertEqual(upgraded.journal.nextFullCalibrationDate, retry)
            let due = await upgraded.dueCalibration(status: idle(lastCalibration: last), allocated: 1, now: retry)
            XCTAssertTrue(isFull(due))
        }
    }

    func testChangedIntervalIsSavedWhileMonitoring() throws {
        var journal = CalibrationJournal()
        journal.recordFull(allocated: 1, deviation: 0, baseDays: 3, date: Date())
        let maintenance = make(journal: journal)
        try maintenance.session.start()
        defer { try? maintenance.session.close(calibration: maintenance.journal) }
        maintenance.calibrationInterval = 86_400
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: files.calibration.path) { usleep(10_000) }
        let stored = try JSONDecoder().decode(CalibrationJournal.self, from: Data(contentsOf: files.calibration))
        XCTAssertEqual(stored.scheduledBaseDays, 1)
        XCTAssertEqual(stored.nextFullCalibrationDate, maintenance.journal.nextFullCalibrationDate)
    }

    func testScreenNeverPostponesDetailedOrFullDeadline() async throws {
        let now = Date(), baseline = now - 86_400
        // The third tick is still outside the first candidate page.
        for index in 0..<8192 { try Data().write(to: URL(fileURLWithPath: root + "/folder/f\(index)")) }
        var journal = CalibrationJournal()
        journal.recordFull(allocated: 8192, deviation: 0, baseDays: 3, date: baseline)
        let deadline = try XCTUnwrap(journal.nextFullCalibrationDate)
        let maintenance = make(journal: journal)
        try maintenance.session.start()
        defer { try? maintenance.session.close(calibration: maintenance.journal) }
        let controller = maintenance.session.controller
        _ = try await readySnapshot(controller)
        func check(_ date: Date) async -> CalibrationScope? {
            await maintenance.dueCalibration(status: idle(lastCalibration: baseline), allocated: 8192, now: date)
        }
        let history = maintenance.session.activity.persistenceRevision
        let first = await check(now), second = await check(now + 900)
        XCTAssertEqual(maintenance.session.activity.persistenceRevision, history)
        XCTAssertNil(first)
        XCTAssertNil(second)
        XCTAssertTrue(maintenance.journal.localRecords.isEmpty)
        XCTAssertEqual(maintenance.journal.lastFullCalibrationDate, baseline)
        XCTAssertEqual(maintenance.journal.nextFullCalibrationDate, deadline)
        guard case .directory(let path)? = await check(now + 86_400) else { return XCTFail("Detailed check missing") }
        XCTAssertEqual(path, root + "/folder")
        let due = await check(deadline)
        XCTAssertTrue(isFull(due))
    }

    func testScreenExcludesPartialRiskyRetryAndUnfinishedChecks() throws {
        let folder = try XCTUnwrap(DirectoryScanner().metadata(atNormalizedPath: root + "/folder"))
        let now = Date(), baseline = now - 86_400
        var journal = CalibrationJournal()
        XCTAssertFalse(journal.canInspect(folder, now: now))
        journal.recordFull(allocated: 1, deviation: 0, baseDays: 3, date: baseline)
        XCTAssertTrue(journal.canInspect(folder, now: now))
        XCTAssertFalse(journal.canInspect(folder, now: now - 1))
        XCTAssertFalse(journal.canInspect(folder, now: now + 86_400))
        var partial = journal, retry = journal, unfinished = journal
        partial.recordPartial(date: baseline, baseDays: 3)
        retry.scheduleRetry(after: now)
        unfinished.pass = CalibrationPass(started: now)
        journal.recordLocal(metadata: folder, allocated: 1, deviation: 2_000_000, date: baseline)
        for unsafe in [partial, retry, unfinished, journal] { XCTAssertFalse(unsafe.canInspect(folder, now: now)) }
    }

    func testLocalChecksAreSpaced() async throws {
        let now = Date()
        let maintenance = make(journal: CalibrationJournal(lastPartialCalibrationDate: now.addingTimeInterval(-2 * 86_400),
                                                           nextFullCalibrationDate: now.addingTimeInterval(86_400)))
        try maintenance.session.start()
        defer { try? maintenance.session.close(calibration: maintenance.journal) }
        func check(_ date: Date) async -> String? {
            let scope = await maintenance.dueCalibration(status: idle(lastCalibration: nil), allocated: 1, now: date)
            if case .directory(let path)? = scope { return path }
            return nil
        }
        let first = await check(now), early = await check(now + 899), next = await check(now + 900)
        XCTAssertEqual(first, root + "/folder")
        XCTAssertNil(early)
        XCTAssertEqual(next, root + "/folder")
    }

    /// The scan can have checked a directory before its events were lost.
    func testLossDuringACalibrationIsCheckedAgain() async throws {
        let loss = Date(timeIntervalSinceReferenceDate: (Date().timeIntervalSinceReferenceDate - 60).rounded())
        for started in [loss - 60, loss + 30] {
            var journal = CalibrationJournal()
            journal.scheduleRecheck(afterLoss: loss)
            journal.pass = CalibrationPass(started: started)
            // The service restarted in between.
            let maintenance = make(journal: try JSONDecoder().decode(CalibrationJournal.self, from: JSONEncoder().encode(journal)))
            try maintenance.session.start()
            let result = await maintenance.calibrate(.full)
            XCTAssertNotNil(result?.calibration)
            let next = try XCTUnwrap(maintenance.journal.nextFullCalibrationDate)
            let scanned = try XCTUnwrap(maintenance.journal.lastFullCalibrationDate)
            if started < loss { XCTAssertEqual(next, scanned + 6 * 3600, "Losses must not lead to one scan after another") }
            else { XCTAssertGreaterThan(next, scanned + 86_000) }
            try maintenance.session.close(calibration: maintenance.journal)
        }
    }

    func testCalibrationRunsOnceAndStopsAtFinish() async throws {
        let maintenance = make()
        try maintenance.session.start()
        defer { try? maintenance.session.close(calibration: maintenance.journal) }
        let running = Task { await maintenance.calibrate(.full) }
        while !maintenance.isCalibrating { await Task.yield() }
        let second = await maintenance.calibrate(.full)
        XCTAssertNil(second)
        maintenance.calibrationInterval = 86_400
        let first = await running.value
        XCTAssertEqual(first?.installed, true)
        let journal = maintenance.journal
        XCTAssertEqual(journal.nextFullCalibrationDate, journal.lastFullCalibrationDate?.addingTimeInterval(86_400),
                       "A setting changed during calibration was ignored")
        XCTAssertFalse(maintenance.isCalibrating)

        let late = Task { await maintenance.calibrate(.directory(root + "/folder")) }
        while !maintenance.isCalibrating { await Task.yield() }
        let final = maintenance.finish()
        let ignored = await late.value
        XCTAssertNil(ignored)
        XCTAssertEqual(maintenance.journal.localRecords, final.localRecords)
        let refused = await maintenance.calibrate(.full)
        XCTAssertNil(refused)
    }

    /// Runs a full calibration in tiny pieces and ends monitoring part of the way through.
    private func interrupt(_ maintenance: MonitoringMaintenance, after directories: Int) async -> CalibrationJournal {
        maintenance.segmentRecordLimit = 1
        let running = Task { await maintenance.calibrate(.full) }
        while maintenance.journal.pass?.directories ?? 0 < directories { await Task.yield() }
        let journal = maintenance.finish()
        let result = await running.value
        XCTAssertNil(result)
        return journal
    }

    private func makeFolders(_ count: Int) throws {
        for index in 0..<count {
            let folder = root + "/more/\(index)"
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try Data(repeating: 1, count: 100).write(to: URL(fileURLWithPath: folder + "/file"))
        }
    }

    func testAutomaticCalibrationYieldsAtSegmentAndResumesAfterPressure() async throws {
        try makeFolders(32)
        let maintenance = make()
        let budget = maintenance.session.controller.workBudget
        try maintenance.session.start()
        defer {
            budget.setPressure(.normal)
            try? maintenance.session.close(calibration: maintenance.finish())
        }
        _ = try await readySnapshot(maintenance.session.controller)
        let deadline = maintenance.journal.nextFullCalibrationDate
        maintenance.segmentRecordLimit = 1
        let running = Task { await maintenance.calibrate(.full, automatic: true) }
        let limit = Date() + 5
        while maintenance.journal.pass?.cursor == nil && Date() < limit { await Task.yield() }
        budget.setPressure(.warning)
        let paused = await running.value
        XCTAssertNil(paused)
        let cursor = try XCTUnwrap(maintenance.journal.pass?.cursor)
        XCTAssertEqual(maintenance.journal.nextFullCalibrationDate, deadline)
        let declined = await maintenance.calibrate(.full, automatic: true)
        XCTAssertNil(declined)
        XCTAssertEqual(maintenance.journal.pass?.cursor, cursor)
        budget.setPressure(.normal)
        maintenance.segmentRecordLimit = nil
        let resumed = await maintenance.calibrate(.full, automatic: true)
        XCTAssertEqual(resumed?.installed, true)
        XCTAssertNil(maintenance.journal.pass)
    }

    func testInterruptedCalibrationContinuesAfterRestart() async throws {
        try makeFolders(40)
        let first = make(journal: CalibrationJournal(volumeUUID: FSEventsWatcher.volumeUUID(for: root)))
        try first.session.start()
        let stopped = await interrupt(first, after: 20)
        try first.session.close(calibration: stopped)
        let unfinished = try XCTUnwrap(first.session.loadCalibration().pass)
        XCTAssertGreaterThanOrEqual(unfinished.directories, 20)
        XCTAssertNil(stopped.lastFullCalibrationDate)

        let journal = first.session.loadCalibration()
        let second = make(journal: journal)
        try second.session.start()
        defer { try? second.session.close(calibration: second.journal) }
        let due = await second.dueCalibration(status: idle(lastCalibration: Date()), allocated: 1, now: Date())
        XCTAssertTrue(isFull(due), "An unfinished calibration was not continued")
        second.segmentRecordLimit = 1
        let result = await second.calibrate(.full)
        XCTAssertNotNil(result?.calibration)
        XCTAssertNil(second.journal.pass)
        XCTAssertNotNil(second.journal.lastFullCalibrationDate)
        let directories = try XCTUnwrap(result?.status.lastRebuildDirectoryCount)

        let whole = await second.calibrate(.full)
        XCTAssertEqual(directories, whole?.status.lastRebuildDirectoryCount, "Finished parts were compared again")
    }

    func testPositionIsSavedOnlyTogetherWithItsCorrections() async throws {
        try makeFolders(40)
        let maintenance = make(journal: CalibrationJournal(volumeUUID: FSEventsWatcher.volumeUUID(for: root)))
        try maintenance.session.start()
        let controller = maintenance.session.controller
        for _ in 0..<500 where controller.currentStatus().completedSaveCount == 0 { try await Task.sleep(for: .milliseconds(10)) }
        // Changes the disk without an event, so that the first segments correct the index.
        controller.withStore { store in
            for index in 0..<40 { store.remove(at: root + "/more/\(index)/file") }
        }
        let saved = controller.savedRevision()
        let journal = await interrupt(maintenance, after: 20)
        XCTAssertEqual(controller.savedRevision(), saved)
        XCTAssertNotNil(journal.pass)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(maintenance.session.loadCalibration().pass, "A crash now would skip corrections that were never saved")
        try maintenance.session.close(calibration: journal)
        XCTAssertEqual(maintenance.session.loadCalibration().pass, journal.pass)
    }

    func testCompletionIsSavedOnlyTogetherWithItsCorrections() async throws {
        try makeFolders(4)
        let maintenance = make(journal: CalibrationJournal(volumeUUID: FSEventsWatcher.volumeUUID(for: root)))
        try maintenance.session.start()
        let session = maintenance.session, controller = session.controller
        for _ in 0..<500 where controller.currentStatus().completedSaveCount == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(controller.withStore { $0.remove(at: root + "/more/1/file") })
        let result = await maintenance.calibrate(.full)
        XCTAssertNotNil(result?.calibration)
        XCTAssertNotNil(maintenance.journal.lastFullCalibrationDate)
        maintenance.calibrationInterval = 86_400 * 2
        maintenance.observe(controller.currentStatus())
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(session.loadCalibration().lastFullCalibrationDate, "A crash now would lose corrections until the next pass")

        controller.configurePersistence(at: files.snapshot, options: PersistenceOptions(interval: 0.1))
        for _ in 0..<500 where session.loadCalibration().lastFullCalibrationDate == nil {
            maintenance.observe(controller.currentStatus())
            try await Task.sleep(for: .milliseconds(10))
        }
        let stored = session.loadCalibration()
        XCTAssertEqual(stored.lastFullCalibrationDate, maintenance.journal.lastFullCalibrationDate)
        XCTAssertEqual(stored.scheduledBaseDays, 2)
        XCTAssertNil(stored.pass)
        try session.close(calibration: maintenance.finish())
    }

    func testOldPassStartsOver() async throws {
        var journal = CalibrationJournal()
        journal.recordFull(allocated: 1, deviation: 0, baseDays: 3, date: Date())
        var pass = CalibrationPass(started: Date() - 90_000)
        pass.cursor = CalibrationCursor(path: root + "/folder", includesChildren: true)
        pass.directories = 1_000_000
        journal.pass = pass
        let maintenance = make(journal: journal)
        try maintenance.session.start()
        defer { try? maintenance.session.close(calibration: maintenance.journal) }
        let due = await maintenance.dueCalibration(status: idle(lastCalibration: Date()), allocated: 1, now: Date())
        XCTAssertFalse(isFull(due), "A stale position counted as due")
        let result = await maintenance.calibrate(.full)
        XCTAssertEqual(result?.status.lastRebuildDirectoryCount, 2)
    }

    func testLowIORestEndsWithMonitoring() async throws {
        let maintenance = make()
        maintenance.lowIOCalibration = true
        try maintenance.session.start()
        defer { try? maintenance.session.close(calibration: maintenance.journal) }
        let result = await maintenance.calibrate(.full)
        XCTAssertNotNil(result?.calibration)
    }

    func testBacklogIsRecordedOnce() throws {
        let folder = base.appendingPathComponent("diagnostics")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let recorder = try DiagnosticsRecorder(url: folder.appendingPathComponent("events.jsonl"))
        let session = try MonitoringSession(root: root, files: files, activity: SpaceActivity(root: root), writer: .init(),
                                        exclusions: [], scopeExclusions: [], recorder: recorder)
        let maintenance = MonitoringMaintenance(session: session, root: root, journal: .init(), calibrationInterval: 86_400,
                                                lowIOCalibration: false, historyQueue: queue)
        var status = MonitoringStatus()
        for milliseconds in [299_999.0, 300_000, 400_000, 1_000, 0, 360_000] {
            status.oldestEventAgeMilliseconds = milliseconds
            maintenance.observe(status)
        }
        XCTAssertEqual(status.backlogMinutes, 6)
        recorder.flush()
        let lines = try String(contentsOf: recorder.url, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.filter { $0.contains("\"event_backlog\"") }.count, 2)
        XCTAssertEqual(lines.filter { $0.contains("\"event_backlog_cleared\"") }.count, 1)
    }
}

extension MonitoringMaintenanceTests {
    func testExternalMaintenanceNeedsLiveActivityAfterSleep() {
        func instant(_ seconds: Double, slept: Double = 0) -> VolumeInstant {
            VolumeInstant(uptime: seconds, elapsed: seconds + slept)
        }
        let first = VolumeActivity(now: instant(0))
        let other = VolumeActivity(now: instant(0))
        func event(_ flag: Int, _ id: UInt64 = 8) -> FileSystemEvent {
            .init(path: "/example/item", flags: UInt32(flag), eventID: id)
        }
        let file = event(kFSEventStreamEventFlagItemModified)
        let done = event(kFSEventStreamEventFlagHistoryDone)
        first.observe([file, done], replaying: true, after: 7, received: instant(1), now: instant(1))
        first.observe([event(kFSEventStreamEventFlagItemModified, 6),
                       event(kFSEventStreamEventFlagMount),
                       event(kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagItemModified)],
                      replaying: false, after: 7, received: instant(2), now: instant(2))
        XCTAssertFalse(first.allowsWork(at: instant(2)))
        first.observe([done, file], replaying: true, after: 7, received: instant(3), now: instant(3))
        XCTAssertTrue(first.allowsWork(at: instant(4)))
        XCTAssertEqual(first.recentChangeUptime(at: instant(4), within: 35), 3)
        XCTAssertNil(other.recentChangeUptime(at: instant(4), within: 35))
        XCTAssertFalse(other.allowsWork(at: instant(4)))
        XCTAssertFalse(first.allowsWork(at: instant(5, slept: 8)))
        first.observe([file], replaying: false, after: 7, received: instant(4), now: instant(6, slept: 8))
        XCTAssertFalse(first.allowsWork(at: instant(36, slept: 8)), "A queued pre-sleep event is not new activity")
        first.observe([file], replaying: false, after: 7, received: instant(37, slept: 100), now: instant(37, slept: 100))
        XCTAssertFalse(first.allowsWork(at: instant(66, slept: 100)))
        XCTAssertTrue(first.allowsWork(at: instant(67, slept: 100)))
        XCTAssertEqual(first.recentChangeUptime(at: instant(67, slept: 100), within: 35), 37)
        XCTAssertNil(first.recentChangeUptime(at: instant(72, slept: 100), within: 35))
        XCTAssertTrue(first.allowsWork(at: instant(72, slept: 100)))
        XCTAssertFalse(first.allowsWork(at: instant(97, slept: 100)))
        first.observe([file], replaying: false, after: 7, received: instant(98, slept: 100), now: instant(98, slept: 100))
        first.reset()
        XCTAssertFalse(first.allowsWork(at: instant(99, slept: 100)))
    }

    func testExternalOverduePassDoesNotOpenAnIdleVolumeOrMoveItsDeadline() async throws {
        let now = Date(), baseline = now - 4 * 86_400
        let maintenance = make()
        let controller = maintenance.session.controller
        controller.requiredVolume = try XCTUnwrap(RootIdentity.read(root)?.volumeUUID)
        let status = idle(lastCalibration: baseline)
        for n in 0..<5 {
            let scope = await maintenance.dueCalibration(status: status, allocated: 100, now: now + Double(n * 86_400))
            XCTAssertNil(scope)
            XCTAssertEqual(maintenance.journal.lastFullCalibrationDate, baseline)
            XCTAssertEqual(maintenance.journal.nextFullCalibrationDate, baseline + 259_200)
        }
        let declined = await maintenance.calibrate(.full, automatic: true)
        XCTAssertNil(declined)
        XCTAssertFalse(maintenance.isCalibrating)
        XCTAssertNil(maintenance.journal.pass)
        _ = maintenance.finish()
    }
}

extension MonitoringMaintenanceTests {
    func testFailedPeriodicHistoryStaysDirtyUntilRetry() async throws {
        let blocked = OSAllocatedUnfairLock(initialState: false)
        let writer = ChangeHistoryStore.Writer(space: CheckpointSpace { _ in
            blocked.withLock { $0 ? 0 : Int64.max }
        })
        let session = try MonitoringSession(root: root, files: files, activity: SpaceActivity(root: root),
                                            writer: writer, exclusions: [], scopeExclusions: [])
        let maintenance = MonitoringMaintenance(session: session, root: root, journal: .init(),
                                               calibrationInterval: 259200, lowIOCalibration: false, historyQueue: queue)
        try session.start()
        defer {
            blocked.withLock { $0 = false }
            try? session.close(calibration: maintenance.finish())
        }
        let now = Date()
        blocked.withLock { $0 = true }
        maintenance.saveHistoryIfDue(revision: 99, now: now)
        try await settle(maintenance)
        XCTAssertEqual(session.controller.currentStatus().historyWriteIssue, .lowSpace)
        XCTAssertTrue(session.controller.currentStatus().isWatching)
        blocked.withLock { $0 = false }
        maintenance.saveHistoryIfDue(revision: 99, now: now + 60)
        XCTAssertFalse(maintenance.isSavingHistory)
        maintenance.saveHistoryIfDue(revision: 99, now: now + 120)
        XCTAssertTrue(maintenance.isSavingHistory)
        try await settle(maintenance)
        XCTAssertNil(session.controller.currentStatus().historyWriteIssue)
        XCTAssertNotNil(ChangeHistoryStore.load(from: files.history)?.activity)
        maintenance.saveHistoryIfDue(revision: 99, now: now + 600)
        XCTAssertFalse(maintenance.isSavingHistory)
    }
}

extension MonitoringMaintenanceTests {
    func testCalibrationRetryWritesOnlyLatestEligibleJournal() async throws {
        let maintenance = make()
        let session = maintenance.session
        try session.start()
        defer { try? session.close(calibration: maintenance.finish()) }
        let url = files.calibration
        let manager = FileManager.default
        try manager.createDirectory(at: url, withIntermediateDirectories: true)
        try Data("test".utf8).write(to: url.appendingPathComponent("file"))
        let now = Date()
        var journal = maintenance.journal
        journal.schedule(now + 120, baseDays: 3)
        session.saveCalibration(journal)
        for _ in 0..<500 where session.controller.currentStatus().calibrationWriteIssue == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(session.controller.currentStatus().calibrationWriteIssue)
        try manager.removeItem(at: url)
        journal.schedule(now + 600, baseDays: 3)
        session.saveCalibration(journal)
        session.retryCalibration(at: now)
        XCTAssertFalse(manager.fileExists(atPath: url.path))
        session.retryCalibration(at: now + 120)
        for _ in 0..<500 where session.controller.currentStatus().calibrationWriteIssue != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(session.controller.currentStatus().calibrationWriteIssue)
        let saved = try JSONDecoder().decode(CalibrationJournal.self, from: Data(contentsOf: url))
        XCTAssertEqual(saved.nextFullCalibrationDate, journal.nextFullCalibrationDate)
    }
}
