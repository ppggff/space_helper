import XCTest
@testable import SpaceHelperApp

final class DiskExclusionTests: XCTestCase {
    private let root = MonitorLocation(id: UUID(), path: "/", kind: .customDirectory, isEnabled: true, excludedPaths: [], monitoredDisks: ["archive", "away"])
    private let drive = MonitorLocation(id: UUID(), path: "/Volumes/Archive", kind: .customDirectory, isEnabled: true,
                                        excludedPaths: [], volumeUUID: "archive", datasetID: UUID(), volumeRoot: "/")
    private let archive = MountedDisk(path: "/Volumes/Archive", name: "Archive", volumeUUID: "archive")

    private var exclusion: LocationDiskOptions {
        var options = LocationDiskOptions(root)
        options.excluded.insert("archive")
        return options
    }

    func testSeparateDiskLocationKeepsMonitoringAndBothHistories() throws {
        let inclusion = DiskInclusion(mounted: [.startup, archive], datasets: [])
        let plan = try XCTUnwrap(inclusion.exclusion(for: root, options: exclusion, among: [root, drive]))
        XCTAssertEqual(plan.changes.map(\.monitoring), [.separate])
        XCTAssertEqual(plan.title(in: .simplifiedChinese), "从「/」排除磁盘「Archive」？")
        XCTAssertEqual(plan.action(in: .simplifiedChinese), "从此位置排除")
        let message = plan.message(in: .simplifiedChinese)
        XCTAssertTrue(message.contains("「/」和「Archive」已有的索引和变化历史都会保留"), message)
        XCTAssertTrue(message.contains("「/Volumes/Archive」的独立监控不受影响"), message)
        XCTAssertTrue(message.contains("磁盘容量仍会显示"))
        XCTAssertFalse(message.contains("删除"))
        XCTAssertFalse(message.contains("停止"))
        XCTAssertEqual(plan.title(in: .english), "Exclude “Archive” from “/”?")
        let english = plan.message(in: .english)
        XCTAssertTrue(english.contains("indexes and change history") && english.contains("will be kept"), english)
        XCTAssertTrue(english.contains("Separate monitoring of “/Volumes/Archive” will be unaffected"), english)
    }

    func testOnlyAnotherGrantCanKeepTheWholeDiskRunning() throws {
        let scope = DiskInclusion(mounted: [.startup, archive], datasets: [])
        let other = MonitorLocation(id: UUID(), path: "/Volumes", kind: .customDirectory, isEnabled: true, excludedPaths: [], monitoredDisks: ["archive", "away"])
        let shared = MonitorLocation(id: UUID(), path: drive.path + "/Photos", kind: .customDirectory, isEnabled: true,
                                     excludedPaths: [], volumeUUID: drive.volumeUUID, datasetID: drive.storageID,
                                     dataRoot: "/", volumeRoot: "/Photos")
        for remaining in [other] {
            let plan = try XCTUnwrap(scope.exclusion(for: root, options: exclusion, among: [root, remaining]))
            XCTAssertEqual(plan.changes.map(\.monitoring), [.shared])
            XCTAssertTrue(plan.message(in: .simplifiedChinese).contains("仍在其他位置的监控范围内"))
        }
        var independent = shared
        independent.dataRoot = nil
        independent.datasetID = UUID()
        var disabled = drive
        disabled.isEnabled = false
        for remaining in [independent, disabled, shared] {
            let plan = try XCTUnwrap(scope.exclusion(for: root, options: exclusion, among: [root, remaining]))
            XCTAssertEqual(plan.changes.map(\.monitoring), [.none])
            XCTAssertTrue(plan.message(in: .simplifiedChinese).contains("停止整盘文件监控"))
        }
    }

    func testRevokingSelectionsIncludesDisconnectedDisks() throws {
        let away = DatasetRegistry.Dataset(id: UUID(), volumeUUID: "away", root: "/", mountPath: "/Volumes/Offline",
                                           excludedPaths: [], locationIDs: [])
        let ignored = MountedDisk(path: "/Volumes/Ignore", name: "Ignore", volumeUUID: "ignored")
        let scope = DiskInclusion(mounted: [.startup, archive, ignored], datasets: [away])
        var current = root
        current.excludedDisks = ["ignored"]
        let all = [current, drive]
        var options = LocationDiskOptions(current)
        XCTAssertNil(scope.exclusion(for: current, options: options, among: all))
        options.set(false, for: "archive")
        options.set(false, for: "away")
        let plan = try XCTUnwrap(scope.exclusion(for: current, options: options, among: all))
        XCTAssertEqual(plan.action(in: .simplifiedChinese), "从此位置排除")
        XCTAssertEqual(plan.changes.map(\.monitoring), [.separate, .none])
        XCTAssertEqual(plan.changes.map(\.disk.volumeUUID), ["archive", "away"])
        let body = plan.message(in: .simplifiedChinese)
        XCTAssertTrue(body.contains("已有的索引和变化历史都会保留"))
        XCTAssertTrue(body.contains("磁盘容量仍会显示"))
        XCTAssertTrue(body.contains("「/Volumes/Offline」将停止整盘文件监控"), body)
        XCTAssertFalse(body.contains("Ignore"))
        XCTAssertEqual(plan.title(in: .english), "Exclude these disks from “/”?")
    }

    func testAddingAWholeDiskSkipWarnsAboutTheSaferDiskSwitchButAnInnerSkipDoesNot() throws {
        let disks = DiskInclusion(mounted: [.startup, archive], datasets: []).disks(of: root)
        for path in ["/Volumes", drive.path] {
            let hint = try XCTUnwrap(DiskExclusion.skippedPathNotice(path, adding: true, disks: disks, in: .simplifiedChinese))
            XCTAssertTrue(hint.contains("将保留「/Volumes/Archive」的索引和变化历史"))
            XCTAssertTrue(hint.contains("「其他磁盘」"))
            let english = try XCTUnwrap(DiskExclusion.skippedPathNotice(path, adding: true, disks: disks, in: .english))
            XCTAssertTrue(english.contains("Other Disks"), english)
        }
        for path in ["/Users", "/Vol", drive.path + "/Photos"] {
            XCTAssertNil(DiskExclusion.skippedPathNotice(path, adding: true, disks: disks, in: .simplifiedChinese))
        }
        let undo = try XCTUnwrap(DiskExclusion.skippedPathNotice(drive.path, adding: false, disks: disks, in: .simplifiedChinese))
        XCTAssertFalse(undo.contains("请取消"))
    }
}
