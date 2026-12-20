import Foundation
import XCTest
import SpaceHelperCore
import SpaceHelperProtocol
@testable import SpaceHelperEngine

final class EngineTests: XCTestCase {
    func testReplaceRetainedSubtreeAndIgnoreStaleReplyAfterRecovery() throws {
        let root = "/private/var"
        let tree = RestrictedRoot(path: SystemTree.audit.path, inode: 2, device: 1)
        func item(_ path: String, _ inode: UInt64, _ bytes: UInt64 = 0) -> FileMetadata {
            FileMetadata(path: path, identity: .init(deviceID: 1, fileID: inode), physicalDeviceID: 1,
                         kind: bytes == 0 ? .directory : .file, logicalSize: bytes, allocatedSize: bytes,
                         dataAllocatedSize: bytes, linkCount: 1, cloneID: nil, cloneReferenceCount: 1,
                         flags: 0, extendedFlags: 0, modificationSeconds: 0, modificationNanoseconds: 0)
        }
        let store = IndexStore(rootPath: root, records: [
            item(root, 1), item(tree.path, 2), item(tree.path + "/old", 3, 4096), item(root + "/other", 4, 1024)
        ])
        let sample = [tree: TreeSize(bytes: 8192, files: 3)]
        for code in [EACCES, EPERM, EIO, 0] {
            let issues = code == 0 ? [] : [ScanIssue(path: tree.path, code: code)]
            store.recordScanCoverage(excludedPaths: [], issues: issues, since: 1)
            let overlay = Overlay(store: store, samples: sample)
            let base = try XCTUnwrap(store.totals(at: root))
            let merged = overlay.size(base, at: root, store: store)
            let expected = code == EACCES || code == EPERM
            XCTAssertEqual(merged.bytes, expected ? 9216 : 5120)
            XCTAssertEqual(merged.files, expected ? 4 : 2)
            XCTAssertEqual(base.allocatedSize, 5120)
            let displayed = overlay.adjusted(base, at: root, store: store)
            XCTAssertEqual(displayed.uniqueAllocatedSize, base.uniqueAllocatedSize)
            XCTAssertEqual(displayed.freeableSize, base.freeableSize)
            XCTAssertEqual(displayed.logicalSize, base.logicalSize)
            XCTAssertEqual(displayed.allocatedSize, merged.bytes)
            let search = overlay.rows(store.search("old", limit: 10), store: store)
            XCTAssertEqual(search.isEmpty, expected)
            let folder = overlay.rows(store.directoryContents(at: root), store: store)
                .first { $0.id == tree.path }
            XCTAssertEqual(folder?.totals?.fileCount, expected ? 3 : 1)
            for excluded in [tree.path, root, tree.path + "/child"] {
                XCTAssertTrue(Overlay(store: store, samples: sample, excluding: [excluded]).values.isEmpty)
            }
            XCTAssertTrue(Overlay(store: store, samples: [tree: TreeSize(bytes: -1, files: 4)]).values.isEmpty)
        }
        store.recordScanCoverage(excludedPaths: [], issues: [.init(path: tree.path, code: EPERM)], since: 2)
        XCTAssertEqual(Overlay(store: store, samples: sample).values, sample)
        XCTAssertTrue(store.move(from: tree.path, to: root + "/renamed", metadata: item(root + "/renamed", 2)))
        XCTAssertTrue(Overlay(store: store, samples: sample).values.isEmpty)
        XCTAssertTrue(store.insert(item(tree.path, 5)))
        XCTAssertTrue(Overlay(store: store, samples: sample).values.isEmpty)
        XCTAssertEqual(Overlay.candidate(at: tree.path, in: store, excluding: [])?.inode, 5)
        XCTAssertTrue(store.remove(at: tree.path))
        XCTAssertNil(Overlay.candidate(at: tree.path, in: store, excluding: []))
    }

    @MainActor
    func testRestrictedSamplerDropsLateRepliesAndRemovesUnavailableTotals() async throws {
        let tree = RestrictedRoot(path: "/private/var/audit", inode: 3, device: 1)
        var calls = [(Result<TreeSize, RestrictedFailure>) -> Void]()
        let sampler = RestrictedSampler { _, reply in calls.append(reply) }
        let size = TreeSize(bytes: 2048, files: 1)
        sampler.poll([tree])
        sampler.poll([tree])
        XCTAssertEqual(calls.count, 1)
        sampler.poll([])
        sampler.poll([tree])
        XCTAssertEqual(calls.count, 2)
        calls[0](.success(size))
        await Task.yield()
        XCTAssertTrue(sampler.samples.isEmpty)
        calls[1](.success(size))
        for _ in 0..<100 where sampler.samples.isEmpty { await Task.yield() }
        XCTAssertEqual(sampler.samples, [tree: size])
        sampler.poll([tree])
        calls[2](.failure(.incomplete))
        for _ in 0..<100 where sampler.failed.isEmpty { await Task.yield() }
        XCTAssertTrue(sampler.samples.isEmpty)
        XCTAssertEqual(sampler.failed, [tree: .incomplete])
        sampler.poll([])
        XCTAssertTrue(sampler.failed.isEmpty)
    }

    func testFixedScopeAndProtocol() throws {
        XCTAssertNil(SystemTree(rawValue: -1))
        XCTAssertNil(SystemTree(rawValue: 99))
        for tree in SystemTree.allCases {
            XCTAssertTrue(["/private/var/", "/Library/", "/System/Library/", "/usr/"].contains(where: tree.path.hasPrefix))
            for other in SystemTree.allCases where other != tree {
                XCTAssertFalse(PathRules.contains(tree.path, under: other.path))
            }
        }
        var report = Report()
        report.version += 1
        let decoded = try JSONDecoder().decode(Report.self, from: JSONEncoder().encode(report))
        XCTAssertNotEqual(decoded.version, ServiceID.version)
    }

    private func fixture(_ body: (URL, URL) throws -> Void) throws {
        let base = URL(fileURLWithPath: "/private/tmp")
            .appendingPathComponent("space-helper-pilot-\(UUID())")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("input")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try body(root, privateDirectory(base.appendingPathComponent("state")))
    }

    func testRejectUnsafeStorageAndAmbiguousRoot() throws {
        try fixture { root, state in
            let link = root.appendingPathComponent("alias")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: state)
            XCTAssertThrowsError(try privateDirectory(link))
            XCTAssertThrowsError(try MonitoringEngine(root: link.path, storage: state))
            XCTAssertThrowsError(try MonitoringEngine(root: state.path, storage: state))
            XCTAssertThrowsError(try MonitoringEngine(root: root.path + "/../input", storage: state))
            XCTAssertEqual(chmod(state.path, 0o755), 0)
            XCTAssertThrowsError(try privateDirectory(state))
        }
    }

    func testLiveIndexQueryIsolationAndRestore() throws {
        try fixture { root, state in
            let nested = root.appendingPathComponent("nested")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
            let input = nested.appendingPathComponent("initial")
            try Data(repeating: 1, count: 8192).write(to: input)
            do {
                let engine = try MonitoringEngine(root: root.path, storage: state)
                XCTAssertThrowsError(try MonitoringEngine(root: root.path, storage: state))
                XCTAssertThrowsError(try engine.report(Request(.read, path: state.path)))
                XCTAssertThrowsError(try engine.report(Request(.read, path: root.path + "/../state")))
                XCTAssertThrowsError(try engine.report(Request(.read, search: String(repeating: "x", count: 257))))
                XCTAssertEqual(try engine.report(Request(.read)).total.files, 1)
                XCTAssertEqual(try engine.report(Request(.read, path: nested.path)).entries.first?.path, input.path)
                let new = root.appendingPathComponent("client-was-away")
                try Data(repeating: 2, count: 32768).write(to: new)
                let deadline = Date().addingTimeInterval(8)
                while engine.measurement()?.files != 2 && Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
                XCTAssertEqual(engine.measurement()?.files, 2)
                let match = try XCTUnwrap(engine.report(Request(.read, search: "client-was-away")).entries.first)
                let row = try XCTUnwrap(engine.report(Request(.read)).entries.first { $0.path == new.path })
                XCTAssertEqual(match.path, new.path)
                XCTAssertEqual(match.size, row.size)
                XCTAssertGreaterThan(match.size.bytes, 0)
                XCTAssertEqual(match.size.files, 1)
                engine.calibrate()
                let calibrationDeadline = Date().addingTimeInterval(5)
                while engine.controller.currentStatus().lastCalibrationDate == nil && Date() < calibrationDeadline {
                    Thread.sleep(forTimeInterval: 0.05)
                }
                XCTAssertNotNil(engine.controller.currentStatus().lastCalibrationDate)
                try engine.stop()
            }
            let files = try FileManager.default.contentsOfDirectory(atPath: state.path)
            XCTAssertTrue(files.contains { $0.hasSuffix(".shidx") })
            XCTAssertTrue(files.contains { $0.hasSuffix(".activity.json") })
            let restored = try MonitoringEngine(root: root.path, storage: state)
            XCTAssertEqual(try restored.report(Request(.read)).total.files, 2)
            XCTAssertGreaterThan(restored.controller.withStore { $0.mappedByteCount }, 0)
            try restored.stop()
        }
    }

    func testCheckpointPreservesRunningSessionAndHistoryAcrossReaders() throws {
        try fixture { root, state in
            let engine = try MonitoringEngine(root: root.path, storage: state)
            defer { try? engine.stop() }
            let initial = try engine.report(Request(.read))
            let file = root.appendingPathComponent("between-clients")
            try Data(repeating: 3, count: 16384).write(to: file)
            let deadline = Date().addingTimeInterval(8)
            var updated = try engine.report(Request(.read))
            while (updated.pending || updated.sessionBytes == 0) && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
                updated = try engine.report(Request(.read))
            }
            XCTAssertGreaterThan(updated.total.bytes, 0)
            XCTAssertEqual(updated.hourlyBytes, updated.total.bytes)
            XCTAssertEqual(updated.sessionBytes, updated.hourlyBytes)
            XCTAssertEqual(updated.recentTrend?.values.reduce(0, +), updated.hourlyBytes)
            XCTAssertGreaterThan(updated.bytesPerSecond ?? 0, 0)
            try engine.checkpoint()
            let saved = try engine.report(Request(.read))
            XCTAssertEqual(saved.session, initial.session)
            XCTAssertEqual(saved.recoveryCount, initial.recoveryCount)
            XCTAssertEqual(saved.cursor, saved.checkpointCursor)
            XCTAssertEqual(saved.historyGap, false)
            XCTAssertEqual(saved.hourlyBytes, updated.hourlyBytes)
            XCTAssertTrue(engine.controller.currentStatus().isWatching)
            let json = try JSONEncoder().encode(saved)
            var previous = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
            for key in ["engineBuild", "session", "recoveryCount", "restoredIndex", "checkpointCursor",
                        "bytesPerSecond", "historyGap", "recentTrend"] { previous[key] = nil }
            let legacy = try JSONDecoder().decode(Report.self, from: JSONSerialization.data(withJSONObject: previous))
            XCTAssertNil(legacy.session)
            XCTAssertEqual(legacy.total, saved.total)
        }
    }

    func testRestrictedCoverageFailuresDoNotMaskStreamErrors() {
        var status = MonitoringStatus()
        status.isWatching = true
        status.lastError = "scan failed"
        func reason(_ path: String, _ code: Int32) -> RestrictedFailure? {
            status.lastScanIssue = ScanIssue(path: path, code: code)
            return MonitoringEngine.restrictedFailure(status, root: "/test")
        }
        XCTAssertEqual(reason("/test/folder", EFTYPE), .subtreePolicy)
        XCTAssertEqual(reason("/test", EFTYPE), .policy)
        XCTAssertEqual(reason("/test", EPERM), .unreadable)
        XCTAssertEqual(reason("/test/folder", EACCES), .incomplete)
        XCTAssertEqual(reason("/test", EMFILE), .unavailable)
        status.isWatching = false
        XCTAssertEqual(reason("/test/folder", EFTYPE), .unavailable)
    }

    func testSharedStreamReplacesStaleDirectoryAndHonorsRevocation() throws {
        try fixture { root, state in
            let events = SharedFSEvents(roots: [root.path])
            var allowed = true
            let sessions = RestrictedSessions(storage: state, sharedEvents: events) { _ in
                guard allowed else { throw RestrictedFailure.policy }
                return root.path
            }
            defer { sessions.shutdown() }
            let id = SystemTree.audit.rawValue
            func firstComplete() -> Int64? {
                let deadline = Date().addingTimeInterval(6)
                repeat {
                    if let value = sessions.measure(id, version: ServiceID.version) { return value.files }
                    Thread.sleep(forTimeInterval: 0.05)
                } while Date() < deadline
                return nil
            }
            try Data([1]).write(to: root.appendingPathComponent("first"))
            XCTAssertEqual(firstComplete(), 1)
            XCTAssertEqual(events.streamCount, 1)
            try FileManager.default.moveItem(at: root, to: root.deletingLastPathComponent().appendingPathComponent("old"))
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            for name in ["new", "second"] { try Data([1]).write(to: root.appendingPathComponent(name)) }
            XCTAssertEqual(firstComplete(), 2)
            XCTAssertEqual(events.streamCount, 1)
            allowed = false
            XCTAssertEqual(sessions.measurement(id, version: ServiceID.version), .failure(.policy))
            XCTAssertEqual(events.streamCount, 0)
        }
    }

    func testRestrictedSessionsRejectUnknownIDsAndExpireWithoutSharingNames() throws {
        try fixture { root, state in
            let file = root.appendingPathComponent("private-name")
            try Data(repeating: 8, count: 4096).write(to: file)
            var allowed = true
            var resolutions = 0
            let sessions = RestrictedSessions(storage: state) { tree in
                resolutions += 1
                guard allowed, tree == .audit else { throw ServiceFailure.invalid }
                return root.path
            }
            defer { sessions.shutdown() }
            let id = SystemTree.audit.rawValue
            XCTAssertNil(sessions.measure(999, version: ServiceID.version))
            XCTAssertNil(sessions.measure(id, version: ServiceID.version + 1))
            XCTAssertEqual(resolutions, 0)
            var result: TreeSize?
            let deadline = Date().addingTimeInterval(5)
            repeat {
                result = sessions.measure(id, version: ServiceID.version)
                if result == nil { Thread.sleep(forTimeInterval: 0.05) }
            } while result == nil && Date() < deadline
            let value = try XCTUnwrap(result)
            XCTAssertEqual(value.files, 1)
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
            XCTAssertEqual(Set(fields.keys), ["bytes", "files"])
            allowed = false
            XCTAssertEqual(sessions.measurement(id, version: ServiceID.version), .failure(.policy))
            XCTAssertFalse(sessions.canExit())
            XCTAssertTrue(sessions.canExit(now: .now() + .seconds(70)))
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: state.path).contains { $0.hasSuffix(".shidx") })
        }
    }
}

@objc private protocol TransportEcho {
    func receive(_ value: Int, reply: @escaping (Int) -> Void)
}

private final class TransportPeer: NSObject, NSXPCListenerDelegate, TransportEcho {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: TransportEcho.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func receive(_ value: Int, reply: @escaping (Int) -> Void) { reply(value) }
}

extension EngineTests {
    func testSharedXPCReusesAConnectionAndRecoversAfterDisconnect() async throws {
        let peer = TransportPeer()
        let listener = NSXPCListener.anonymous()
        listener.delegate = peer
        listener.resume()
        defer { listener.invalidate(); withExtendedLifetime(peer) {} }
        let endpoint = listener.endpoint
        var opened = 0
        let transport = SharedXPC {
            opened += 1
            let connection = NSXPCConnection(listenerEndpoint: endpoint)
            connection.remoteObjectInterface = NSXPCInterface(with: TransportEcho.self)
            return connection
        }

        func read(_ value: Int) async throws -> Int {
            try await withCheckedThrowingContinuation { continuation in
                do {
                    try transport.send(timeout: 2, completion: { (result: Result<Int, Error>) in
                        continuation.resume(with: result)
                    }) { connection, call, replied, lost in
                        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in lost() }) as? TransportEcho else {
                            lost()
                            return
                        }
                        proxy.receive(value) { result in
                            replied()
                            call.finish(.success(result))
                        }
                    }
                } catch { continuation.resume(throwing: error) }
            }
        }

        for value in 0..<100 {
            let response = try await read(value)
            XCTAssertEqual(response, value)
        }
        XCTAssertEqual(opened, 1)

        var staleFailure: (() -> Void)?
        let lost = expectation(description: "the interrupted request completes once")
        try transport.send(timeout: 2, completion: { (result: Result<Int, Error>) in
            guard case .failure(ServiceFailure.disconnected) = result else { return XCTFail("Expected disconnect") }
            lost.fulfill()
        }) { _, _, _, disconnect in
            staleFailure = disconnect
            disconnect()
        }
        await fulfillment(of: [lost], timeout: 2)
        do {
            _ = try await read(100)
            XCTFail("Reconnect should wait for the backoff")
        } catch ServiceFailure.disconnected {}
        XCTAssertEqual(opened, 1)

        try await Task.sleep(for: .milliseconds(300))
        let recovered = try await read(101)
        XCTAssertEqual(recovered, 101)
        staleFailure?()
        let unaffected = try await read(102)
        XCTAssertEqual(unaffected, 102)
        XCTAssertEqual(opened, 2)
    }
}
