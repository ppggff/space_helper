import Darwin
import CoreServices
import CSpaceHelper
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

extension DynamicAggregateTests {
    private func fileEvent(_ path: String, _ action: Int = kFSEventStreamEventFlagItemModified) -> FileSystemEvent {
        .init(path: path, flags: UInt32(action | kFSEventStreamEventFlagItemIsFile), eventID: 1)
    }

    private func read(_ reader: DailyAggregate, _ root: RestrictedRoot) throws -> TreeSize {
        try reader.measure(inode: root.inode, device: root.device, proof: root.proof)
    }

    private func checkFullWalk(_ result: TreeSize, _ root: RestrictedRoot,
                               file: StaticString = #filePath, line: UInt = #line) {
        var fresh = SHPartialTotals()
        XCTAssertEqual(SHMeasureTotals(root.path, root.inode, &fresh), 0, file: file, line: line)
        XCTAssertEqual(result.bytes, fresh.bytes, file: file, line: line)
        XCTAssertEqual(result.files, fresh.files, file: file, line: line)
        XCTAssertEqual(result.partialGeneration != nil, fresh.missing != 0, file: file, line: line)
    }

    func testIncrementalChangesAndNestedRootsMatchFullWalk() throws {
        try fixture { base, reader in
            let dir = base.appendingPathComponent("input")
            let nested = dir.appendingPathComponent("nested")
            let f = nested.appendingPathComponent("测试.dat")
            let other = dir.appendingPathComponent("测试.dat")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            try Data(repeating: 7, count: 8192).write(to: other)
            let roots = try [dir, nested].map(key)
            let owner = DispatchQueue(label: "test.incremental")
            try owner.sync {
                reader.start(on: owner)
                defer { reader.stop() }
                func verify(_ events: [FileSystemEvent]) throws {
                    reader.invalidate(events)
                    for root in roots { checkFullWalk(try read(reader, root), root) }
                }
                try verify([])
                try Data().write(to: f)
                try verify([fileEvent(f.path, kFSEventStreamEventFlagItemCreated)])
                try Data(repeating: 1, count: 32768).write(to: f)
                try verify([fileEvent(f.path), fileEvent(f.path)])
                try Data(repeating: 1, count: 4096).write(to: f)
                try verify([fileEvent(f.path)])
                try FileManager.default.removeItem(at: f)
                try verify([fileEvent(f.path, kFSEventStreamEventFlagItemRemoved)])
                XCTAssertEqual(reader.fullMeasurements, 2)
                XCTAssertEqual(reader.incrementalRefreshes, 8)
                try verify([.init(path: "/outside", flags: UInt32(kFSEventStreamEventFlagUserDropped), eventID: 2)])
                XCTAssertEqual(reader.fullMeasurements, 4)
                XCTAssertFalse(FileManager.default.fileExists(atPath: base.appendingPathComponent("storage").path))
            }
        }
    }

    func testLinkSwapAndPartialCoverageNeverReuseStaleBytes() throws {
        try XCTSkipIf(geteuid() == 0)
        try fixture { base, reader in
            let fm = FileManager.default
            let dir = base.appendingPathComponent("input")
            let child = dir.appendingPathComponent("child")
            let f = child.appendingPathComponent("file")
            let other = base.appendingPathComponent("outside")
            try fm.createDirectory(at: child, withIntermediateDirectories: true)
            try fm.createDirectory(at: other, withIntermediateDirectories: false)
            try Data(repeating: 1, count: 4096).write(to: dir.appendingPathComponent("stable"))
            try Data(repeating: 2, count: 16384).write(to: f)
            try Data(repeating: 3, count: 65536).write(to: other.appendingPathComponent("file"))
            let root = try key(dir)
            let owner = DispatchQueue(label: "test.partial")
            try owner.sync {
                reader.start(on: owner)
                defer { reader.stop() }
                XCTAssertEqual(try read(reader, root).files, 2)
                XCTAssertEqual(chmod(child.path, 0), 0)
                defer { chmod(child.path, 0o700) }
                reader.invalidate([fileEvent(f.path)])
                let partial = try read(reader, root)
                checkFullWalk(partial, root)
                XCTAssertEqual(partial.files, 1)
                XCTAssertNotNil(partial.partialGeneration)
                XCTAssertEqual(chmod(child.path, 0o700), 0)
                reader.invalidate([fileEvent(f.path)])
                checkFullWalk(try read(reader, root), root)
                try fm.removeItem(at: child)
                try fm.createSymbolicLink(at: child, withDestinationURL: other)
                reader.invalidate([fileEvent(f.path)])
                let after = try read(reader, root)
                XCTAssertEqual(after.files, 1)
                checkFullWalk(after, root)
                XCTAssertEqual(reader.incrementalRefreshes, 0)
                try fm.removeItem(at: child)
            }
        }
    }

    func testResourceLimitsTopologyAndHardLinksFallBack() throws {
        try fixture { base, _ in
            let fm = FileManager.default
            let dir = base.appendingPathComponent("input")
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let f = dir.appendingPathComponent("file")
            let second = dir.appendingPathComponent("second")
            let third = dir.appendingPathComponent("third")
            try Data(repeating: 1, count: 8192).write(to: f)
            try fm.linkItem(at: f, to: second)
            let reader = DailyAggregate(storage: base.appendingPathComponent("storage").path, indexLimit: 2)
            let root = try key(dir)
            let owner = DispatchQueue(label: "test.limit")
            try owner.sync {
                reader.start(on: owner)
                defer { reader.stop() }
                func verify(_ events: [FileSystemEvent]) throws {
                    reader.invalidate(events)
                    checkFullWalk(try read(reader, root), root)
                }
                try verify([])
                try Data(repeating: 1, count: 32768).write(to: f)
                try verify([fileEvent(f.path)])
                try Data().write(to: third)
                try verify([fileEvent(third.path, kFSEventStreamEventFlagItemCreated)])
                try Data(repeating: 1, count: 8192).write(to: third)
                try verify([fileEvent(third.path)])
                try fm.removeItem(at: second)
                try verify([fileEvent(second.path, kFSEventStreamEventFlagItemRemoved)])
                try fm.moveItem(at: third, to: second)
                try verify([fileEvent(second.path, kFSEventStreamEventFlagItemRenamed)])
                try verify((0...RestrictedChanges.limit).map { fileEvent(dir.path + "/file-\($0)") })
                XCTAssertEqual(reader.fullMeasurements, 7)
                XCTAssertEqual(reader.incrementalRefreshes, 0)
            }
        }
    }
}

extension DynamicAggregateTests {
    func testChangedParentAndMissedSiblingRequireFreshListing() throws {
        try fixture { base, reader in
            let fm = FileManager.default
            let rootURL = base.appendingPathComponent("input")
            let old = rootURL.appendingPathComponent("sub")
            let file = old.appendingPathComponent("target")
            try fm.createDirectory(at: old, withIntermediateDirectories: true)
            try Data(count: 4096).write(to: file)
            let root = try key(rootURL)
            let owner = DispatchQueue(label: "test.parent")
            try owner.sync {
                reader.start(on: owner)
                defer { reader.stop() }
                XCTAssertEqual(try read(reader, root).files, 1)
                try fm.moveItem(at: old, to: base.appendingPathComponent("old"))
                try fm.createDirectory(at: old, withIntermediateDirectories: false)
                try Data(count: 16384).write(to: file)
                try Data(count: 8192).write(to: old.appendingPathComponent("second"))
                reader.invalidate([fileEvent(file.path)])
                checkFullWalk(try read(reader, root), root)
                XCTAssertEqual(reader.fullMeasurements, 2)
                XCTAssertEqual(reader.incrementalRefreshes, 0)
                var reading = SHFileReading()
                for path in ["../old/target", "/old/target", "sub/../target", "sub//target", "sub/./target"] {
                    XCTAssertNotEqual(SHReadMeasuredFile(root.path, root.inode, path, nil, 0, &reading), 0)
                }
            }
        }
    }

    func testReplacedAncestorWithSameLeafParentForcesFullMeasurement() throws {
        try fixture { base, reader in
            let fm = FileManager.default
            let input = base.appendingPathComponent("input")
            let ancestor = input.appendingPathComponent("a")
            let moved = base.appendingPathComponent("moved")
            let parent = ancestor.appendingPathComponent("b")
            let file = parent.appendingPathComponent("file")
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            try Data(count: 4096).write(to: file)
            try Data(count: 8192).write(to: ancestor.appendingPathComponent("old"))
            let root = try key(input)
            let owner = DispatchQueue(label: "test.ancestor")
            try owner.sync {
                reader.start(on: owner)
                defer { reader.stop() }
                XCTAssertEqual(try read(reader, root).files, 2)
                let originalParent = try key(parent).inode
                let originalFile = try key(file).inode
                try fm.moveItem(at: ancestor, to: moved)
                try fm.createDirectory(at: ancestor, withIntermediateDirectories: false)
                try fm.moveItem(at: moved.appendingPathComponent("b"), to: parent)
                try Data(count: 32768).write(to: file)
                try Data(count: 65536).write(to: ancestor.appendingPathComponent("new"))
                XCTAssertEqual(try key(parent).inode, originalParent)
                XCTAssertEqual(try key(file).inode, originalFile)
                // Only the leaf event has arrived.
                reader.invalidate([fileEvent(file.path)])
                checkFullWalk(try read(reader, root), root)
                XCTAssertEqual(reader.fullMeasurements, 2)
                XCTAssertEqual(reader.incrementalRefreshes, 0)
            }
        }
    }

    func testEventsWhileWorkerQueuedRemainPending() throws {
        try fixture { base, _ in
            let dir = base.appendingPathComponent("input")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let file = dir.appendingPathComponent("new")
            let root = try key(dir)
            let work = OperationQueue()
            work.isSuspended = true
            let reader = DailyAggregate(storage: base.appendingPathComponent("storage").path, workers: work)
            let owner = DispatchQueue(label: "test.queued")
            defer { owner.sync { reader.stop() } }
            let finished = expectation(description: "queued measurement completes")
            owner.sync {
                reader.start(on: owner)
                reader.request(inode: root.inode, device: root.device, proof: root.proof, on: owner,
                               deadline: .now() + 32) { result in
                    XCTAssertEqual(try? result.get().files, 1)
                    finished.fulfill()
                }
                reader.invalidate([fileEvent(file.path)])
            }
            try Data(count: 4096).write(to: file)
            work.isSuspended = false
            wait(for: [finished], timeout: 5)
            try owner.sync {
                checkFullWalk(try read(reader, root), root)
                XCTAssertEqual(reader.fullMeasurements + reader.incrementalRefreshes, 2)
            }
        }
    }

    func testRegistrationCheckRepairsMissingFirstHintWithoutPolling() throws {
        try fixture { base, reader in
            let dir = base.appendingPathComponent("input")
            let file = dir.appendingPathComponent("mutable")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            try Data(count: 4096).write(to: file)
            let root = try key(dir)
            let owner = DispatchQueue(label: "test.registration")
            try owner.sync {
                reader.start(on: owner)
                defer { reader.stop() }
                let first = try read(reader, root)
                try Data(repeating: 3, count: 32768).write(to: file)
                // The serial owner cannot consume any real callbacks here.
                XCTAssertEqual(try read(reader, root).bytes, first.bytes)
                reader.verifyRegistration()
                XCTAssertEqual(reader.fullMeasurements, 1)
                checkFullWalk(try read(reader, root), root)
                checkFullWalk(try read(reader, root), root)
                XCTAssertEqual(reader.fullMeasurements, 2)
            }
        }
    }

    func testRealFileEventUpdatesWithoutWaitingForExpiry() throws {
        try verifyRealUpdate(immediate: true)
    }

    func testRealFileEventAfterRegistrationCheck() throws {
        try verifyRealUpdate(immediate: false)
    }

    private func verifyRealUpdate(immediate: Bool) throws {
        try fixture { base, reader in
            let dir = base.appendingPathComponent("input")
            let file = dir.appendingPathComponent("mutable")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            try Data(count: 4096).write(to: file)
            let root = try key(dir)
            let owner = DispatchQueue(label: "test.real-event")
            defer { owner.sync { reader.stop() } }
            let initial = try owner.sync {
                reader.start(on: owner)
                return try read(reader, root)
            }
            let first: TreeSize
            if immediate {
                first = initial
            } else {
                // Exercise steady-state notifications independently of the
                // one-shot registration check, with the same read deadline.
                let registered = DispatchSemaphore(value: 0)
                owner.asyncAfter(deadline: .now() + 1.1) { registered.signal() }
                XCTAssertEqual(registered.wait(timeout: .now() + 5), .success)
                first = try owner.sync { try read(reader, root) }
            }
            let handle = try FileHandle(forWritingTo: file)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(repeating: 17, count: 32768))
            try handle.close()
            let deadline = Date().addingTimeInterval(12)
            var updated = first
            while updated.bytes == first.bytes, Date() < deadline {
                Thread.sleep(forTimeInterval: 0.1)
                updated = try owner.sync { try read(reader, root) }
            }
            XCTAssertGreaterThan(updated.bytes, first.bytes)
            checkFullWalk(updated, root)
            print("Restricted live update: full=\(owner.sync { reader.fullMeasurements }) incremental=\(owner.sync { reader.incrementalRefreshes })")
        }
    }
}
