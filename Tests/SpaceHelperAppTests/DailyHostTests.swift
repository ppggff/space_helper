import os
import XCTest
@testable import SpaceHelperApp
@testable import SpaceHelperCore
import SpaceHelperProtocol

@MainActor
final class DailyHostTests: XCTestCase {
    /// Answers access checks from a script, then keeps granting access.
    private final class Access: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (script: [Int32](), checks: 0, onMain: false))
        private let gate = OSAllocatedUnfairLock<DispatchSemaphore?>(initialState: nil)

        var checks: Int { state.withLock { $0.checks } }
        var ranOnMain: Bool { state.withLock { $0.onMain } }
        func next(_ errors: [Int32]) { state.withLock { $0.script = errors; $0.checks = 0 } }
        func hold(_ semaphore: DispatchSemaphore?) { gate.withLock { $0 = semaphore } }

        func read() -> DiskAccessReading {
            let main = Thread.isMainThread
            let error = state.withLock { state in
                state.checks += 1
                state.onMain = state.onMain || main
                return state.script.isEmpty ? 0 : state.script.removeFirst()
            }
            _ = gate.withLock { $0 }?.wait(timeout: .now() + 10)
            return DiskAccessSettings.read(paths: ["/fixture.db"]) { _ in error }
        }
    }

    private struct Fixture {
        let base: URL
        let id = UUID()
        let access: Access
        let host: DailyHost
        var log: URL { base.appendingPathComponent("Diagnostics/monitor-\(id.uuidString).jsonl") }
        @MainActor func page() async throws -> DailyResponse { try await host.handle(.init(op: .page, id: id)) }
    }

    private func fixture() throws -> Fixture {
        let manager = FileManager.default
        let parent = manager.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("host-check-\(UUID())")
        // The host samples no volumes for a folder with this name.
        let base = parent.appendingPathComponent("access-probe")
        let root = parent.appendingPathComponent("input")
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        try manager.createDirectory(at: base, withIntermediateDirectories: true)
        addTeardownBlock { try? manager.removeItem(at: parent) }
        try Data(repeating: 1, count: 4096).write(to: root.appendingPathComponent("file"))
        let settings = base.appendingPathComponent("settings.json")
        let access = Access()
        let value = Fixture(base: base, access: access, host: DailyHost(
            settingsURL: settings, recheckDelay: .milliseconds(5), probe: { access.read() }, mountedDisks: { [.startup] }))
        var stored = StoredMonitoringSettings(
            locations: [.init(id: value.id, path: root.path, kind: .customDirectory, isEnabled: true, excludedPaths: [])],
            selectedID: value.id, activeIDs: [value.id], showWindowAtLaunch: false,
            calibrationMinutes: 4320, historyRetentionDays: 7)
        stored.fileMonitoringRequested = true
        stored.fullDiskAccessAcknowledged = true
        stored.diagnosticsEnabled = true
        try JSONEncoder().encode(stored).write(to: settings)
        return value
    }

    /// Returns the session once monitoring runs.
    private func started(_ value: Fixture) async throws -> UUID {
        for _ in 0..<1000 {
            let page = try await value.page()
            if page.warming != true, page.rows?.count == 1 { return try XCTUnwrap(page.session) }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw Failure("Monitoring did not start")
    }

    func testMonitoringOutlivesUnconfirmedAccessChecks() async throws {
        let value = try fixture()
        let session = try await started(value)
        for (script, checks) in [([EPERM], 2), ([EPERM, EACCES], 3), ([ETIMEDOUT], 1), ([EPERM, EIO], 2)] {
            value.access.next(script)
            let granted = try await value.host.handle(.init(op: .synchronize)).granted
            XCTAssertTrue(granted, "\(script)")
            XCTAssertEqual(value.access.checks, checks, "\(script)")
            let page = try await value.page()
            XCTAssertEqual(page.session, session, "\(script)")
        }
        XCTAssertFalse(value.access.ranOnMain)
        _ = try await value.host.handle(.init(op: .drain))
        var failures: [Substring] = []
        // The recorder writes in the background.
        _ = await eventually {
            let log = (try? String(contentsOf: value.log, encoding: .utf8)) ?? ""
            failures = log.split(separator: "\n").filter { $0.contains("\"disk_access_check\"") && !$0.contains("\"granted\"") }
            return failures.count >= 6
        }
        XCTAssertEqual(failures.count, 6)
        XCTAssertTrue(failures.contains { $0.contains("\"fixture.db\":\"\(ETIMEDOUT)\"") })
    }

    func testMonitoringStopsAfterRepeatedDenialsAndResumes() async throws {
        let value = try fixture()
        let session = try await started(value)
        value.access.next([EPERM, EPERM, EPERM])
        let denied = try await value.host.handle(.init(op: .synchronize)).granted
        XCTAssertFalse(denied)
        XCTAssertEqual(value.access.checks, 3)
        do {
            _ = try await value.page()
            XCTFail("A denied service answered a directory request")
        } catch is DailyFailure {}
        // An unclear result does not restore access.
        value.access.next([EIO, EIO, EIO])
        let unclear = try await value.host.handle(.init(op: .synchronize)).granted
        XCTAssertFalse(unclear)
        value.access.next([EPERM])
        let restored = try await value.host.handle(.init(op: .synchronize)).granted
        XCTAssertTrue(restored)
        let next = try await started(value)
        XCTAssertNotEqual(next, session)
        _ = try await value.host.handle(.init(op: .drain))
    }

    func testDirectoriesStayReadableDuringASlowAccessCheck() async throws {
        let value = try fixture()
        let session = try await started(value)
        let gate = DispatchSemaphore(value: 0)
        value.access.next([])
        value.access.hold(gate)
        let check = Task { try await value.host.handle(.init(op: .synchronize)).granted }
        let waiting = await eventually { value.access.checks == 1 }
        XCTAssertTrue(waiting)
        let page = try? await value.page()
        let probe = try? await value.host.handle(.init(op: .probe))
        XCTAssertEqual(probe?.granted, true)
        XCTAssertEqual(value.access.checks, 1)
        value.access.hold(nil)
        gate.signal()
        XCTAssertEqual(page?.session, session)
        XCTAssertEqual(page?.rows?.count, 1)
        let granted = try await check.value
        XCTAssertTrue(granted)
        _ = try await value.host.handle(.init(op: .drain))
    }

    func testDrainDoesNotWaitForMoreAccessChecks() async throws {
        let value = try fixture()
        _ = try await started(value)
        let gate = DispatchSemaphore(value: 0)
        value.access.next([EPERM, EPERM, EPERM])
        value.access.hold(gate)
        let check = Task { try await value.host.handle(.init(op: .synchronize)).granted }
        let waiting = await eventually { value.access.checks == 1 }
        XCTAssertTrue(waiting)
        let drain = Task { _ = try await value.host.handle(.init(op: .drain)) }
        // Requests are refused once the drain is registered.
        var refused = false
        for _ in 0..<1000 where !refused {
            do { _ = try await value.page() } catch { refused = true }
            await Task.yield()
        }
        XCTAssertTrue(refused)
        value.access.hold(nil)
        gate.signal()
        try await drain.value
        XCTAssertEqual(value.access.checks, 1)
        let granted = try await check.value
        XCTAssertTrue(granted)
    }
}

extension DailyHostTests {
    func testCloseFailureKeepsTheWriterUntilRetryWithoutReplacingHealthySession() async throws {
        let value = try fixture()
        let settings = value.base.appendingPathComponent("settings.json")
        var configuration = try JSONDecoder().decode(StoredMonitoringSettings.self, from: Data(contentsOf: settings))
        let other = UUID(), manager = FileManager.default
        let root = value.base.deletingLastPathComponent().appendingPathComponent("healthy")
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        try Data("fixture".utf8).write(to: root.appendingPathComponent("item"))
        configuration.locations.append(.init(id: other, path: root.path, kind: .customDirectory,
                                              isEnabled: true, excludedPaths: []))
        configuration.activeIDs.insert(other)
        func publish() throws { try JSONEncoder().encode(configuration).write(to: settings, options: .atomic) }
        try publish()
        let session = try await started(value)
        func healthy() async throws -> UUID {
            for _ in 0..<500 {
                let page = try await value.host.handle(.init(op: .page, id: other))
                if page.warming != true, page.rows?.count == 1 { return try XCTUnwrap(page.session) }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw Failure("Other dataset did not become readable")
        }
        let original = try await healthy()
        let blocker = value.base.appendingPathComponent("locations/\(value.id.uuidString).calibration.json")
        if manager.fileExists(atPath: blocker.path) { try manager.removeItem(at: blocker) }
        try manager.createDirectory(at: blocker, withIntermediateDirectories: true)
        try Data("retain".utf8).write(to: blocker.appendingPathComponent("file"))
        configuration.locations[0].isEnabled = false
        try publish()
        do {
            _ = try await value.host.handle(.init(op: .synchronize))
            XCTFail("A failed close must not acknowledge removal")
        } catch {}
        await value.host.tick()
        let stillServing = try await healthy()
        XCTAssertEqual(stillServing, original)
        configuration.locations[0].isEnabled = true
        try publish()
        try manager.removeItem(at: blocker)
        _ = try await value.host.handle(.init(op: .synchronize))
        let reopened = try await started(value)
        XCTAssertNotEqual(reopened, session)
        let retained = try await healthy()
        XCTAssertEqual(retained, original)
        _ = try await value.host.handle(.init(op: .drain))
    }
}
