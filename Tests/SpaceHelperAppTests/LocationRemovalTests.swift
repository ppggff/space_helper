import XCTest
@testable import SpaceHelperApp

final class LocationRemovalTests: XCTestCase {
    private let root = MonitorLocation(id: UUID(), path: "/", kind: .customDirectory, isEnabled: true, excludedPaths: [], monitoredDisks: ["archive"])
    private let drive = MonitorLocation(id: UUID(), path: "/Volumes/Archive", kind: .customDirectory, isEnabled: true,
                                        excludedPaths: [], volumeUUID: "archive", datasetID: UUID(), volumeRoot: "/")

    private func inclusion(mounted: Bool = true) -> DiskInclusion {
        let disk = MountedDisk(path: drive.path, name: "Archive", volumeUUID: drive.volumeUUID)
        let data = DatasetRegistry.Dataset(id: drive.storageID, volumeUUID: drive.volumeUUID, root: "/",
                                           mountPath: disk.path, excludedPaths: [], locationIDs: [drive.id])
        return DiskInclusion(mounted: mounted ? [.startup, disk] : [.startup], datasets: [data], lastNames: ["archive": "Archive"])
    }

    func testRemovingSeparateDiskWithAnExplicitParentGrant() {
        for mounted in [true, false] {
            let plan = inclusion(mounted: mounted).removal(of: drive, among: [root, drive])
            XCTAssertTrue(plan.standard.keepsIndex)
            XCTAssertFalse(plan.standard.deletesData)
            XCTAssertNil(plan.stopping)
            XCTAssertEqual(plan.includedBy, "/")
            XCTAssertEqual(plan.button(in: .simplifiedChinese), "仅移除位置")
            XCTAssertEqual(plan.title(in: .simplifiedChinese), "移除监控位置「Archive」？")
            let message = plan.message(in: .simplifiedChinese)
            XCTAssertTrue(message.contains("将保留「/Volumes/Archive」的索引和变化历史"))
            XCTAssertTrue(message.contains("「/」的监控范围内"))
            XCTAssertFalse(message.contains("删除"))
            let english = plan.message(in: .english)
            XCTAssertTrue(english.contains("index and change history for “/Volumes/Archive” will be kept"), english)
            XCTAssertTrue(english.contains("covered by “/”"), english)
            XCTAssertFalse(english.contains("deleted"))
        }
    }

    func testRootThatDoesNotIncludeTheDiskCannotKeepItsHistory() {
        var excluded = root, disabled = root, skipped = root, off = root
        excluded.excludedDisks = ["archive"]
        disabled.isEnabled = false
        skipped.excludedPaths = ["/Volumes"]
        off.monitoredDisks = nil
        off.includesDisks = false
        for remaining in [[], [excluded], [disabled], [skipped], [off]] {
            let plan = inclusion().removal(of: drive, among: remaining + [drive])
            XCTAssertNil(plan.includedBy)
            XCTAssertFalse(plan.standard.keepsIndex)
            XCTAssertTrue(plan.standard.deletesData)
            XCTAssertEqual(plan.button(in: .simplifiedChinese), "移除并删除索引和历史")
            let message = plan.message(in: .simplifiedChinese)
            XCTAssertTrue(message.contains("将永久删除「/Volumes/Archive」的本地索引和变化历史"))
            XCTAssertTrue(message.contains("磁盘上的文件不受影响"))
            XCTAssertFalse(message.contains("保留"))
            XCTAssertTrue(plan.message(in: .english).contains("permanently deleted"))
        }
    }

    func testPrimaryAndAdditionalDiskCanHaveDifferentOutcomes() {
        let shared = inclusion().removal(of: root, among: [root, drive])
        XCTAssertFalse(shared.standard.keepsIndex)
        XCTAssertEqual(shared.standard.disksToKeep.map(\.path), [drive.path])
        XCTAssertTrue(shared.standard.disksToRemove.isEmpty)
        let message = shared.message(in: .simplifiedChinese)
        XCTAssertTrue(message.contains("将保留「Archive」的索引和变化历史"))
        XCTAssertTrue(message.contains("将永久删除「/」的本地索引和变化历史"))
        let last = inclusion().removal(of: root, among: [root])
        XCTAssertEqual(last.standard.disksToRemove.map(\.path), [drive.path])
        XCTAssertFalse(last.message(in: .simplifiedChinese).contains("保留"))
    }

    func testSharedFolderChoicesExplicitlyDescribeBothOutcomes() throws {
        let folder = MonitorLocation(id: UUID(), path: "/Projects", kind: .customDirectory, isEnabled: true, excludedPaths: [])
        let child = MonitorLocation(id: UUID(), path: "/Projects/Work", kind: .customDirectory, isEnabled: true,
                                    excludedPaths: [], datasetID: folder.storageID, dataRoot: folder.path)
        let scope = DiskInclusion(mounted: [.startup], datasets: [])
        let removeChild = scope.removal(of: child, among: [folder, child])
        XCTAssertTrue(removeChild.standard.keepsIndex)
        XCTAssertNil(removeChild.stopping)
        XCTAssertTrue(removeChild.message(in: .simplifiedChinese).contains("「/Projects/Work」使用上级目录的索引。"))
        let plan = scope.removal(of: folder, among: [folder, child])
        XCTAssertTrue(plan.standard.keepsIndex)
        XCTAssertFalse(try XCTUnwrap(plan.stopping).keepsIndex)
        let message = plan.message(in: .simplifiedChinese)
        XCTAssertTrue(message.contains(child.path))
        XCTAssertTrue(message.contains("「移除位置，继续监控」\n将保留索引和变化历史。"))
        XCTAssertTrue(message.contains("「移除并停止监控」\n将永久删除本地索引和变化历史。"))
        XCTAssertEqual(message.components(separatedBy: "「/Projects」").count, 2)
        let english = plan.message(in: .english)
        XCTAssertTrue(english.contains("The data for “/Projects” is shared with “/Projects/Work”."), english)
        XCTAssertTrue(english.contains("will be kept") && english.contains("permanently deleted"), english)
        var disabled = child
        disabled.id = UUID()
        disabled.path = "/Projects/Notes"
        disabled.isEnabled = false
        let retained = scope.removal(of: folder, among: [folder, child, disabled])
        XCTAssertTrue(try XCTUnwrap(retained.stopping).keepsIndex)
        XCTAssertTrue(retained.message(in: .simplifiedChinese).contains(disabled.path))
        XCTAssertFalse(retained.message(in: .simplifiedChinese).contains("删除"))
    }

    func testSubfolderAloneCannotAuthorizeTheWholeDisk() throws {
        let child = MonitorLocation(id: UUID(), path: drive.path + "/Photos", kind: .customDirectory, isEnabled: true,
                                    excludedPaths: [], volumeUUID: drive.volumeUUID, datasetID: drive.storageID,
                                    dataRoot: "/", volumeRoot: "/Photos")
        let plan = inclusion().removal(of: root, among: [root, child])
        XCTAssertFalse(plan.standard.keepsIndex)
        XCTAssertTrue(plan.standard.disksToRemove.isEmpty)
        XCTAssertNil(plan.stopping)
        XCTAssertEqual(plan.standard.disksToKeep.map(\.path), [drive.path])
        XCTAssertFalse(plan.message(in: .simplifiedChinese).contains("仍会完整监控"))
    }
}
