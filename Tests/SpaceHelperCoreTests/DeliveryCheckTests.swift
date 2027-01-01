import CoreServices
import os
import XCTest
@testable import SpaceHelperCore

/// These use the real event service.
final class DeliveryCheckTests: XCTestCase {
    private var base: URL!
    private let policy = DeliveryCheck.Policy(interval: 0.3, timeout: 4, lookup: 60, silence: 0.5)

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("delivery-\(UUID())")
        for name in ["root", "state/Delivery"] {
            try FileManager.default.createDirectory(at: base.appendingPathComponent(name), withIntermediateDirectories: true)
        }
    }

    override func tearDown() { try? FileManager.default.removeItem(at: base) }

    private func eventually(_ message: String, timeout: TimeInterval = 40, _ condition: () -> Bool, line: UInt = #line) {
        let deadline = Date() + timeout
        while Date() < deadline {
            if condition() { return }
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTFail(message, line: line)
    }

    func testDisconnectedStreamIsOpenedAgain() throws { try checkReopening(volume: false) }

    func testDisconnectedVolumeStreamIsOpenedAgain() throws { try checkReopening(volume: true) }

    func testStreamIsCheckedAfterItsHistory() throws {
        let file = base.appendingPathComponent("state/Delivery/check")
        let watcher = FSEventsWatcher(paths: [base.appendingPathComponent("root").path],
                                      sinceWhen: FSEventsGetCurrentEventId(), latency: 0.05) { _ in }
        watcher.deliveryPolicy = policy
        watcher.deliveryPolicy.silence = 600
        XCTAssertTrue(watcher.checkDelivery(with: file))
        XCTAssertTrue(watcher.start())
        defer { watcher.stop() }
        eventually("check") { FileManager.default.fileExists(atPath: file.path) }
    }

    func testStreamThatStopsDuringItsHistoryIsDisconnected() throws {
        let reports = OSAllocatedUnfairLock(initialState: [UInt64]()), file = base.appendingPathComponent("state/Delivery/check")
        var policy = policy
        policy.silence = 3
        let check = DeliveryCheck(file: file.path, policy: policy) { finding, confirmed in
            XCTAssertEqual(finding, .disconnected)
            reports.withLock { $0.append(confirmed) }
            return true
        }
        let cursor = FSEventsGetCurrentEventId()
        check.start(history: cursor)
        defer { check.stop() }
        for _ in 0..<20 {
            check.receivedHistory(done: false)
            Thread.sleep(forTimeInterval: 0.2)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "The history was still arriving")
        eventually("finding") { reports.withLock { !$0.isEmpty } }
        XCTAssertEqual(reports.withLock { $0.first }, cursor, "Nothing after the start was certain")
    }

    private func checkReopening(volume: Bool) throws {
        let received = OSAllocatedUnfairLock(initialState: [FileSystemEvent]())
        let root = base.appendingPathComponent("root"), file = base.appendingPathComponent("state/Delivery/check")
        let prefix = PathRules.canonicalEventPath(base.path, under: "/")
        let watcher = FSEventsWatcher(paths: [volume ? "/" : root.path], latency: 0.05) { events in
            let own = events.filter { $0.isUnconfirmed || $0.uncertaintyFlags != 0 || PathRules.canonicalEventPath($0.path, under: "/").hasPrefix(prefix) }
            received.withLock { $0 += own }
        }
        watcher.deliveryPolicy = policy
        XCTAssertTrue(watcher.checkDelivery(with: file))
        XCTAssertTrue(watcher.start())
        defer { watcher.stop() }
        func modified() -> Date? { (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date }
        var touches = Set<Date>()
        eventually("regular checks") {
            if let date = modified() { touches.insert(date) }
            return touches.count >= 4
        }
        try Data([1]).write(to: root.appendingPathComponent("before"))
        eventually("event") { received.withLock { $0.contains { $0.path.hasSuffix("/before") } } }
        XCTAssertFalse(received.withLock { $0.contains { $0.isUnconfirmed || $0.path.hasSuffix("/Delivery/check") } })

        let cursor = FSEventsGetCurrentEventId()
        watcher.disconnectForTesting()
        eventually("loss") { received.withLock { $0.contains(where: \.isUnconfirmed) } }
        let confirmed = try XCTUnwrap(received.withLock { $0.first(where: \.isUnconfirmed) }).eventID
        XCTAssertGreaterThan(confirmed, 0)
        let loss = try XCTUnwrap(received.withLock { $0.first { $0.uncertaintyFlags != 0 } })
        XCTAssertEqual(loss.uncertaintyFlags, UInt32(kFSEventStreamEventFlagUserDropped))
        XCTAssertGreaterThan(loss.eventID, max(confirmed, cursor), "The range has to end where the new stream begins")
        try Data([1]).write(to: root.appendingPathComponent("after"))
        eventually("event after the loss") { received.withLock { $0.contains { $0.path.hasSuffix("/after") } } }
        Thread.sleep(forTimeInterval: 5)
        XCTAssertEqual(received.withLock { $0.filter(\.isUnconfirmed).count }, 1, "The new stream was not trusted")
    }

    func testEventMissingFromTheJournalIsLost() throws {
        let findings = OSAllocatedUnfairLock(initialState: [DeliveryCheck.Finding]())
        let check = DeliveryCheck(file: base.appendingPathComponent("state/check").path, policy: policy,
                                  touch: { _ in true }) { finding, _ in findings.withLock { $0.append(finding) }; return true }
        check.start()
        eventually("finding") { findings.withLock { !$0.isEmpty } }
        XCTAssertEqual(findings.withLock { $0.first }, .lost)
        check.stop()
    }

    /// A lost event proves nothing about the time until the next one arrives.
    func testLossLastsUntilAnEventArrives() throws {
        let resumed = OSAllocatedUnfairLock(initialState: [UInt64]())
        let reports = OSAllocatedUnfairLock(initialState: [UInt64]()), arrives = OSAllocatedUnfairLock(initialState: false)
        let created = OSAllocatedUnfairLock<DeliveryCheck?>(uncheckedState: nil)
        let check = DeliveryCheck(file: base.appendingPathComponent("state/check").path,
                                  policy: .init(interval: 0.1, timeout: 0.2, lookup: 60), touch: { _ in
            if arrives.withLock({ $0 }) { created.withLockUnchecked { $0 }?.received(.max) }
            return true
        }) { finding, confirmed in
            if finding == .resumed {
                resumed.withLock { $0.append(confirmed) }
                return true
            }
            XCTAssertEqual(finding, .lost)
            reports.withLock { $0.append(confirmed) }
            return true
        }
        created.withLockUnchecked { $0 = check }
        defer { check.stop(); created.withLockUnchecked { $0 = nil } }
        check.start()
        eventually("losses") { reports.withLock { $0.count } >= 2 }
        arrives.withLock { $0 = true }
        eventually("resumed") { resumed.withLock { !$0.isEmpty } }
        let all = reports.withLock { $0 }
        XCTAssertEqual(all, all.sorted())
        XCTAssertLessThan(all[0], try XCTUnwrap(all.last))
        Thread.sleep(forTimeInterval: 1)
        XCTAssertEqual(resumed.withLock { $0.count }, 1)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(resumed.withLock { $0.first }), try XCTUnwrap(all.last))
        XCTAssertEqual(reports.withLock { $0.count }, all.count, "Reported again although events arrive")
    }

    func testReplacedJournalCountsAsDisconnected() {
        let journal = OSAllocatedUnfairLock<String?>(initialState: "old"), findings = OSAllocatedUnfairLock(initialState: 0)
        let accepts = OSAllocatedUnfairLock(initialState: false)
        let check = DeliveryCheck(file: base.path + "/state/check", policy: .init(interval: 0.05, timeout: 0.05, lookup: 1),
                                  touch: { _ in false }, journalID: { journal.withLock { $0 } }) { finding, _ in
            XCTAssertEqual(finding, .disconnected)
            findings.withLock { $0 += 1 }
            return accepts.withLock { $0 }
        }
        check.start()
        defer { check.stop() }
        journal.withLock { $0 = nil }
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(findings.withLock { $0 }, 0, "An unreadable ID is not a new journal")
        journal.withLock { $0 = "new" }
        eventually("repeated while it cannot be handled") { findings.withLock { $0 } >= 2 }
        accepts.withLock { $0 = true }
        Thread.sleep(forTimeInterval: 0.3)
        let count = findings.withLock { $0 }
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(findings.withLock { $0 }, count)
    }

    func testUnwritableFileProvesNothing() {
        let findings = OSAllocatedUnfairLock(initialState: 0), touches = OSAllocatedUnfairLock(initialState: 0)
        let check = DeliveryCheck(file: base.path + "/state/check", policy: .init(interval: 0.05, timeout: 0.05, lookup: 1),
                                  touch: { _ in touches.withLock { $0 += 1 }; return false }) { _, _ in findings.withLock { $0 += 1 }; return true }
        check.start()
        eventually("retries") { touches.withLock { $0 } >= 4 }
        check.stop()
        XCTAssertEqual(findings.withLock { $0 }, 0)
    }
}
