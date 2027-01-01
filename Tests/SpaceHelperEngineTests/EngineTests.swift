import Foundation
import XCTest
import SpaceHelperCore
import SpaceHelperProtocol
@testable import SpaceHelperEngine

final class EngineTests: XCTestCase {
    func testReplaceRetainedSubtreeAndIgnoreStaleReplyAfterRecovery() throws {
        let root = "/private/var"
        let tree = RestrictedRoot(path: "/private/var/audit", inode: 2, device: 1)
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

    private func fixture(_ body: (URL, URL) throws -> Void) throws {
        let base = URL(fileURLWithPath: "/private/tmp")
            .appendingPathComponent("space-helper-engine-\(UUID())")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("input")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try body(root, privateDirectory(base.appendingPathComponent("state")))
    }

    func testRejectUnsafeStorage() throws {
        try fixture { root, state in
            let link = root.appendingPathComponent("alias")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: state)
            XCTAssertThrowsError(try privateDirectory(link))
            XCTAssertEqual(chmod(state.path, 0o755), 0)
            XCTAssertThrowsError(try privateDirectory(state))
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
