import Foundation
import XCTest
@testable import SpaceHelperCore

final class DirectoryAuditEvidenceTests: XCTestCase {
    private let origin = Date(timeIntervalSince1970: 1_800_000_000)
    private let scope = DirectoryAuditEvidence.Scope("/r/a")

    private func evidence(_ changes: [(Int, Int64, ActivitySource)], gap: Bool = false,
                          issues: Set<String> = [], ledger: Bool = false) -> DirectoryAuditEvidence {
        let engine = SpaceActivity(root: "/r", now: origin)
        for (offset, amount, source) in changes {
            engine.record(["/r/a": amount], source: source, now: origin + Double(offset), owners: ["/r/a"])
        }
        let end = origin + 7380
        var archive = engine.archive(scope: [], eventID: 0, records: 1, allocated: 0, now: end)
        if gap { archive.gaps = [.init(start: origin + 3600, end: origin + 3650)] }
        return DirectoryAuditEvidence(scope: scope, delta: 100, indexed: 60, checkpoint: origin + 7210,
            from: origin, history: archive, selected: Array(archive.hours.values), unavailable: issues,
            ledgerSince: ledger ? origin + 3600 : nil)
    }

    func testRestrictedActivityOutsideCheckpointPairIsNotComparedToRawIndex() {
        let result = evidence([(10, 100, .restricted)], gap: true, issues: ["/r/a"], ledger: true)
        XCTAssertEqual(result.restricted, 100)
        XCTAssertEqual(result.reason, .restricted)
        XCTAssertEqual(evidence([], issues: ["/r/a/sub"]).reason, .coverage)
        XCTAssertEqual(evidence([], issues: ["/r/ab"]).reason, .unresolved)
    }

    func testSameMinuteCannotBeAttributedToOneSideOfSave() {
        XCTAssertEqual(evidence([(7220, 40, .live)]).reason, .sameMinute)
        XCTAssertEqual(evidence([(7270, 40, .live)]).reason, .laterMinutes)
        XCTAssertEqual(evidence([(7270, 39, .live)]).reason, .unresolved)
        XCTAssertEqual(evidence([(7220, -2, .live), (7270, 40, .live)]).reason, .sameMinute)
    }

    func testGapAloneIsNotAnExplanation() {
        let ambiguous = evidence([(4000, 100, .live)], gap: true, ledger: true)
        XCTAssertTrue(ambiguous.crossesGap)
        XCTAssertEqual(ambiguous.reason, .unresolved)
        XCTAssertEqual(evidence([(30, 40, .live)], gap: true).reason, .beforeGap)
        XCTAssertEqual(evidence([(30, 40, .live)], gap: true, ledger: true).reason, .beforeLedger)
        XCTAssertEqual(evidence([(30, 39, .live)], gap: true, ledger: true).reason, .unresolved)
    }

    func testRemainderExcludesNestedSourcesAndCoverageOnlyOnce() {
        let scope = DirectoryAuditEvidence.Scope("/r/a", listed: ["/r/a", "/r/a/b", "/r/a/b/c", "/r/ab"])
        XCTAssertEqual(scope.value(["/r/a": 120, "/r/a/b": 70, "/r/a/b/c": 50]), 50)
        XCTAssertFalse(scope.intersects("/r/a/b/c"))
        XCTAssertTrue(scope.intersects("/r/a/unlisted"))
        XCTAssertTrue(scope.intersects("/r"))
        XCTAssertFalse(scope.intersects("/r/ab"))
    }
}
