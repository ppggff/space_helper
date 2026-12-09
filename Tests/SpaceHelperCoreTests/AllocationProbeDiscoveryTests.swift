import Foundation
import XCTest
@testable import SpaceHelperCore

final class AllocationProbeDiscoveryTests: XCTestCase {
    func testFullCandidateSetSurvivesCheckpointAndTracksDirectoryMove() throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("allocation-probe-\(UUID())")
        let root = fixture.appendingPathComponent("root")
        let original = root.appendingPathComponent("before")
        let moved = root.appendingPathComponent("after")
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }

        for number in 0..<40 {
            let url = original.appendingPathComponent("disk-\(number)")
            try Data().write(to: url)
            let file = try FileHandle(forWritingTo: url)
            try file.truncate(atOffset: 2 * 1024 * 1024 * 1024)
            try file.close()
        }
        try Data([1]).write(to: original.appendingPathComponent("small"))
        let scanner = DirectoryScanner()
        let (index, _) = try scanner.buildReplacementIndex(root: root.path)
        XCTAssertEqual(index.allocationProbeCandidates().count, 40)

        let snapshots = SnapshotStore()
        let url = fixture.appendingPathComponent("index.shidx")
        try snapshots.save(snapshots.makeSnapshot(from: index, fsEventsUUID: nil), to: url)
        XCTAssertEqual(index.allocationProbeCandidates().count, 40)
        let restored = snapshots.store(from: try snapshots.load(from: url))
        XCTAssertTrue(restored.discoverAllocationProbeRows())
        XCTAssertEqual(restored.allocationProbeCandidates().count, 40)

        try FileManager.default.moveItem(at: original, to: moved)
        let movedRoot = try XCTUnwrap(scanner.metadata(at: moved.path))
        XCTAssertTrue(restored.move(from: original.path, to: moved.path, metadata: movedRoot))
        XCTAssertTrue(restored.allocationProbeCandidates().allSatisfy { $0.path.hasPrefix(moved.path + "/") })
        XCTAssertTrue(restored.remove(at: moved.path))
        XCTAssertTrue(restored.allocationProbeCandidates().isEmpty)
    }
}
