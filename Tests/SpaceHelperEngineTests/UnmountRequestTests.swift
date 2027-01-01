import DiskImageFixtures
import Foundation
import XCTest
import SpaceHelperCore
@testable import SpaceHelperEngine

/// Ejects real disk images through the system while a session monitors them.
final class UnmountRequestTests: XCTestCase {
    private var base: URL!
    private var root: String { base.path + "/mnt" }
    private var session: MonitoringSession!
    private var recorder: DiagnosticsRecorder!

    override func setUpWithError() throws {
        base = URL(fileURLWithPath: "/private/tmp/unmount-\(UUID())")
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        try hdiutil("create", "-size", "40m", "-fs", "APFS", "-volname", "Eject", base.path + "/disk.dmg")
        try attach()
        for folder in 0..<40 {
            try FileManager.default.createDirectory(atPath: root + "/\(folder)", withIntermediateDirectories: false)
            for file in 0..<100 { XCTAssertTrue(FileManager.default.createFile(atPath: root + "/\(folder)/\(file)", contents: nil)) }
        }
        let files = MonitoringFiles(snapshot: base.appendingPathComponent("state/disk.shidx"))
        try FileManager.default.createDirectory(at: base.appendingPathComponent("state"), withIntermediateDirectories: true)
        recorder = try DiagnosticsRecorder(url: base.appendingPathComponent("state/events.jsonl"))
        session = try MonitoringSession(root: root, files: files, activity: SpaceActivity(root: root), writer: .init(),
                                        exclusions: files.exclusions(root: root, configured: [], recorder: recorder),
                                        scopeExclusions: [], recorder: recorder)
        try session.start()
        // Creating the disk can still be reported after the start.
        XCTAssertTrue(waitUntil { self.status.eventQueueCaughtUp && self.records >= 4_041 })
    }

    override func tearDownWithError() throws {
        try? session?.close()
        var folder = stat(), mount = stat()
        if stat(root, &mount) == 0, stat(base.path, &folder) == 0, mount.st_dev != folder.st_dev {
            try TestImage.forceDetach(base.appendingPathComponent("disk.dmg"), at: root)
        }
        try FileManager.default.removeItem(at: base)
    }

    private var status: MonitoringStatus { session.controller.currentStatus() }
    private var records: Int { session.controller.withStore { $0.recordCount } }
    private func attach() throws { try hdiutil("attach", base.path + "/disk.dmg", "-mountpoint", root, "-nobrowse") }

    private func startHdiutil(_ arguments: [String]) throws -> Process {
        let process = TestImage.command(arguments + ["-quiet"])
        try process.run()
        return process
    }

    private func hdiutil(_ arguments: String...) throws {
        try TestImage.run(arguments + ["-quiet"])
    }

    private func waitUntil(timeout: TimeInterval = 40, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return condition()
    }

    func testNormalEjectSucceedsWhileTheDiskIsBeingRead() throws {
        let before = session.controller.withStore { $0.records }
        let finished = DispatchSemaphore(value: 0)
        let controller = session.controller
        let segments = Counter(), cancel = DispatchSemaphore(value: 0)
        defer { cancel.signal() }
        Thread.detachNewThread {
            while cancel.wait(timeout: .now()) == .timedOut && !controller.currentStatus().isRootUnavailable {
                if case .waiting = controller.calibrateSegment() { Thread.sleep(forTimeInterval: 0.01) } else { segments.increment() }
            }
            finished.signal()
        }
        XCTAssertTrue(waitUntil { segments.value > 3 })
        let requested = ProcessInfo.processInfo.systemUptime
        try hdiutil("detach", root)
        print("EJECT_DURING_READ seconds=\(ProcessInfo.processInfo.systemUptime - requested)")
        XCTAssertTrue(waitUntil { self.status.isRootUnavailable })
        XCTAssertEqual(finished.wait(timeout: .now() + 20), .success)
        XCTAssertEqual(session.controller.withStore { $0.records }, before)
    }

    func testAbandonedAndClosedRegistrationsDoNotOutliveTheirOwners() throws {
        // An error can discard a session without an explicit close. A later
        // eject on any disk used to call through the discarded object's address.
        for attempt in 0..<12 {
            weak var released: IndexController?
            try autoreleasepool {
                let controller = IndexController(rootPath: root)
                released = controller
                let requests = try XCTUnwrap(UnmountRequests(root: root) { controller.prepareForUnmount() })
                if attempt.isMultiple(of: 2) {
                    requests.stop()
                    requests.stop()
                }
            }
            XCTAssertTrue(waitUntil { released == nil })
        }
        // The original live registration must still cooperate with the eject.
        try hdiutil("detach", root)
        XCTAssertTrue(waitUntil { self.status.isRootUnavailable })
    }

    func testStopWaitsForAnEjectAlreadyBeingHandled() throws {
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let stopping = DispatchSemaphore(value: 0), stopped = DispatchSemaphore(value: 0)
        let requests = try XCTUnwrap(UnmountRequests(root: root) {
            entered.signal()
            XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
        })
        let eject = try startHdiutil(["detach", root])
        XCTAssertEqual(entered.wait(timeout: .now() + 30), .success)
        DispatchQueue.global().async {
            stopping.signal()
            requests.stop()
            stopped.signal()
        }
        XCTAssertEqual(stopping.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(stopped.wait(timeout: .now() + 0.2), .timedOut)
        release.signal()
        XCTAssertEqual(stopped.wait(timeout: .now() + 10), .success)
        eject.waitUntilExit()
        XCTAssertEqual(eject.terminationStatus, 0)
    }

    func testClosingDuringTheStartLeavesNoRequestHandler() throws {
        let folder = base.appendingPathComponent("plain")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let files = MonitoringFiles(snapshot: base.appendingPathComponent("state/plain.shidx"))
        let started = try MonitoringSession(root: folder.path, files: files, activity: SpaceActivity(root: folder.path), writer: .init(),
                                        exclusions: [], scopeExclusions: [])
        let held = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0), done = DispatchGroup()
        Thread.detachNewThread { started.controller.withStore { _ in held.signal(); release.wait() } }
        held.wait()
        DispatchQueue.global().async(group: done) {
            do { try started.start(); XCTFail("The start should have been given up") } catch {}
        }
        Thread.sleep(forTimeInterval: 0.3)
        DispatchQueue.global().async(group: done) {
            do { try started.close() } catch { XCTFail("\(error)") }
        }
        Thread.sleep(forTimeInterval: 0.3)
        release.signal()
        XCTAssertEqual(done.wait(timeout: .now() + 30), .success)
        XCTAssertFalse(started.answersUnmountRequests)
    }

    func testMonitoringResumesWhenAnotherProgramKeepsTheDisk() throws {
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/bin/sh")
        holder.arguments = ["-c", "exec 3<'\(root)/0/0'; sleep 120"]
        try holder.run()
        defer { holder.terminate() }
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertNil(status.recoveryRetryDelay)
        XCTAssertThrowsError(try hdiutil("detach", root))
        XCTAssertFalse(status.isRootUnavailable)
        let added = root + "/added"
        XCTAssertTrue(FileManager.default.createFile(atPath: added, contents: Data([1])))
        XCTAssertTrue(waitUntil { self.session.controller.withStore { $0.record(at: added) != nil } })
        XCTAssertTrue(waitUntil { self.status.eventQueueCaughtUp })
        XCTAssertEqual(records, IndexStore(rootPath: root, records: try DirectoryScanner().scan(root: root).records).recordCount)
        // hdiutil may wait longer than the resume interval before reporting a busy disk.
        // Check both transitions even when monitoring has already resumed by then.
        recorder.flush()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let events = try Data(contentsOf: recorder.url).split(separator: 0x0a).map { try decoder.decode(DiagnosticsEvent.self, from: $0) }
        let paused = try XCTUnwrap(events.lastIndex { $0.category == "root_suspended" && $0.details["reason"] == "unmounting" })
        let resumed = try XCTUnwrap(events.lastIndex { $0.category == "root_resumed" })
        XCTAssertLessThan(paused, resumed)
        XCTAssertGreaterThanOrEqual(events[resumed].date.timeIntervalSince(events[paused].date), IndexController.unmountWait - 1)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}
