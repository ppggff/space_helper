import Foundation
import XCTest
@testable import SpaceHelperCore
@testable import SpaceHelperEngine

final class LocalCalibrationBudgetTests: XCTestCase {
    private let root = "/test"
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func controller(external: Bool, files: Int = 16_383) -> IndexController {
        func item(_ path: String, _ id: UInt64, bytes: UInt64 = 0) -> FileMetadata {
            FileMetadata(path: path, identity: .init(deviceID: 1, fileID: id), physicalDeviceID: 1,
                         kind: bytes == 0 ? .directory : .file, logicalSize: bytes, allocatedSize: bytes,
                         dataAllocatedSize: bytes, linkCount: 1, cloneID: nil, cloneReferenceCount: 1,
                         flags: 0, extendedFlags: 0, modificationSeconds: 0, modificationNanoseconds: 0)
        }
        let child = root + "/large/child"
        var items = [item(root, 1), item(root + "/large", 2), item(child, 3),
                     item(root + "/large/extra", 4, bytes: 4096)]
        for i in 0..<files {
            items.append(item(child + "/\(i)", UInt64(i + 5), bytes: 4096))
        }
        let controller = IndexController(rootPath: root, store: IndexStore(rootPath: root, records: items))
        if external { controller.requiredVolume = UUID() }
        return controller
    }

    private var baseline: CalibrationJournal {
        var journal = CalibrationJournal()
        journal.recordFull(allocated: 1, deviation: 0, baseDays: 3, date: now - 90_000)
        return journal
    }

    func testSelectsBoundedChildInsteadOfLargeAncestorOnlyOnExternalVolume() {
        for external in [true, false] {
            let controller = controller(external: external)
            let selected = baseline.nextLocalCandidate(controller: controller, root: root, now: now, screened: [:])
            XCTAssertEqual(selected?.path, root + (external ? "/large/child" : "/large"))
        }
    }

    func testRiskyChildWithinBudgetRetainsPriorityOutsideTheWindow() throws {
        let controller = controller(external: true)
        let child = try XCTUnwrap(controller.withStore { $0.record(at: root + "/large/child") })
        var journal = baseline
        journal.recordLocal(metadata: child, allocated: 1, deviation: 2_000_000, date: now - 7_200)
        _ = controller.nextCalibrationCandidates(priority: [])
        let selected = journal.nextLocalCandidate(controller: controller, root: root, now: now, screened: [:])
        XCTAssertEqual(selected, child)
    }

    func testOversizedPriorityAndOrdinaryCandidatesAreFiltered() throws {
        let controller = controller(external: true, files: 16_384)
        let large = try XCTUnwrap(controller.withStore { $0.record(at: root + "/large") })
        var journal = baseline
        journal.recordLocal(metadata: large, allocated: 1, deviation: 2_000_000, date: now - 7_200)
        let hint = ScreenedDirectory(path: large.path, revisit: now - 1)
        XCTAssertNil(journal.nextLocalCandidate(controller: controller, root: root, now: now,
                                                screened: [large.identity: hint]))
        // Advance into a window with no directory rows. Neither priority
        // source can bypass the limit, but the unfiltered API still sees it.
        XCTAssertNil(journal.nextLocalCandidate(controller: controller, root: root, now: now, screened: [:]))
        XCTAssertTrue(controller.nextCalibrationCandidates(priority: [large.path]).contains { $0.metadata == large })
    }
}
