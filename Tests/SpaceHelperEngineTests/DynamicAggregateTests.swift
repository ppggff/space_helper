import Darwin
import Foundation
import XCTest
import SpaceHelperCore
import SpaceHelperProtocol
@testable import SpaceHelperEngine

final class DynamicAggregateTests: XCTestCase {
    private func fixture(_ body: (URL, DailyAggregate) throws -> Void) throws {
        let root = URL(fileURLWithPath: "/private/tmp/aggregate-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let reader = DailyAggregate(storage: root.appendingPathComponent("storage").path)
        defer { reader.stop() }
        try body(root, reader)
    }

    private func key(_ url: URL) throws -> RestrictedRoot {
        let entry = try XCTUnwrap(DirectoryScanner().metadata(at: url.path))
        return RestrictedRoot(path: entry.path, inode: entry.identity.fileID, device: entry.identity.deviceID)
    }

    func testProofReplacementRenameAndStorage() throws {
        try fixture { base, reader in
            let fm = FileManager.default
            let input = base.appendingPathComponent("denied")
            let moved = base.appendingPathComponent("moved")
            let state = base.appendingPathComponent("storage")
            for url in [input, state] { try fm.createDirectory(at: url, withIntermediateDirectories: false) }
            func read(_ item: RestrictedRoot) throws -> TreeSize {
                try reader.measure(inode: item.inode, device: item.device, proof: item.proof)
            }
            let old = try key(input)
            XCTAssertThrowsError(try read(key(state)))
            XCTAssertThrowsError(try read(key(base)))
            XCTAssertThrowsError(try reader.measure(inode: old.inode, device: old.device, proof: Data(repeating: 1, count: 32)))
            try Data(repeating: 1, count: 12000).write(to: input.appendingPathComponent("file"))
            try fm.createSymbolicLink(at: input.appendingPathComponent("link"), withDestinationURL: base)
            XCTAssertEqual(try read(old).files, 1)
            try fm.moveItem(at: input, to: moved)
            try fm.createDirectory(at: input, withIntermediateDirectories: false)
            XCTAssertThrowsError(try read(old))
            XCTAssertEqual(try read(key(input)).files, 0)
            XCTAssertEqual(try read(key(moved)).files, 1)
        }
    }

    func testFreshPartialExcludesFormerlyReadableSubtree() throws {
        try XCTSkipIf(geteuid() == 0)
        try fixture { base, reader in
            let input = base.appendingPathComponent("input")
            let sub = input.appendingPathComponent("protected")
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            defer { chmod(sub.path, 0o700) }
            let root = try key(input)
            func read() throws -> TreeSize {
                try reader.measure(inode: root.inode, device: root.device, proof: root.proof)
            }
            let bytes = Data(repeating: 8, count: 16384)
            try bytes.write(to: sub.appendingPathComponent("old"))
            try bytes.write(to: input.appendingPathComponent("ok"))
            XCTAssertEqual(try read().files, 2)
            XCTAssertEqual(chmod(sub.path, 0), 0)
            let result = try read()
            XCTAssertEqual(result.files, 1)
            XCTAssertNotNil(result.partialGeneration)
            XCTAssertEqual(try read().partialGeneration, result.partialGeneration)
            XCTAssertEqual(chmod(sub.path, 0o700), 0)
            XCTAssertNil(try read().partialGeneration)
            XCTAssertEqual(try read().files, 2)
        }
    }

    func testNewDenialAndParentCoalescing() throws {
        try fixture { base, _ in
            let parent = base.appendingPathComponent("new")
            let child = parent.appendingPathComponent("below")
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
            let store = IndexStore(rootPath: base.path, records: try DirectoryScanner().scan(root: base.path).records)
            func roots(_ denied: [URL]) -> Set<RestrictedRoot> {
                store.recordScanCoverage(excludedPaths: [], issues: denied.map { ScanIssue(path: $0.path, code: EPERM) }, since: 1)
                return Overlay.candidates(in: store, excluding: [])
            }
            XCTAssertTrue(roots([]).isEmpty)
            XCTAssertEqual(roots([child]), [try key(child)])
            XCTAssertEqual(roots([parent, child]), [try key(parent)])
            XCTAssertTrue(Overlay.candidates(in: store, excluding: [child.path]).isEmpty)
            XCTAssertTrue(roots([]).isEmpty)
        }
    }
}

extension DynamicAggregateTests {
    func testRequestsCoalesceAndExpireWithoutBlockingOwner() throws {
        try fixture { base, _ in
            let work = OperationQueue()
            let owner = DispatchQueue(label: "aggregate.test")
            let service = DailyAggregate(storage: base.appendingPathComponent("state").path, workers: work)
            let path = base.appendingPathComponent("probe")
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            let item = try key(path)
            let replies = expectation(description: "two observers")
            replies.expectedFulfillmentCount = 2
            let release = DispatchSemaphore(value: 0)
            let started = DispatchSemaphore(value: 0)
            work.addOperation {
                started.signal()
                _ = release.wait(timeout: .now() + 8)
            }
            defer { release.signal(); owner.sync { service.stop() } }
            XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
            work.isSuspended = true
            owner.sync {
                service.request(inode: item.inode, device: item.device, proof: item.proof, on: owner,
                                deadline: .now() - .seconds(1)) { XCTAssertEqual($0, .failure(.catchingUp)) }
                XCTAssertEqual(work.operationCount, 1)
                for _ in 0..<2 {
                    service.request(inode: item.inode, device: item.device, proof: item.proof, on: owner,
                                    deadline: .now() + .seconds(32)) { result in
                        XCTAssertEqual(try? result.get().files, 0)
                        replies.fulfill()
                    }
                }
                XCTAssertEqual(work.operationCount, 2)
            }
            work.isSuspended = false
            wait(for: [replies], timeout: 4)
        }
    }
}
