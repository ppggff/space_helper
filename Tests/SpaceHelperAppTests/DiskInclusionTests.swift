import os
import XCTest
@testable import SpaceHelperApp
@testable import SpaceHelperCore
@testable import SpaceHelperEngine
import SpaceHelperProtocol

/// Disks that are monitored because they are mounted below a location.
@MainActor
final class DiskInclusionTests: DiskImageTestCase {
    private var state: URL { settings.deletingLastPathComponent() }

    // MARK: - Decisions

    func testKindOfADisk() {
        func kind(_ transport: String?, _ fileSystem: String = "apfs", model: String? = nil, roles: [String] = [], folder: Bool = false) -> DiskKind {
            DiskKind.classify(transport: transport, model: model, fileSystem: fileSystem, roles: roles, hasBackupFolder: folder)
        }
        for fileSystem in ["apfs", "hfs", "exfat", "msdos", "ntfs"] { XCTAssertEqual(kind("USB", fileSystem), .regular) }
        XCTAssertEqual(kind("PCI-Express", roles: ["Data"]), .regular)
        XCTAssertEqual(kind("Virtual Interface"), .image)
        XCTAssertEqual(kind("USB", model: "Disk Image"), .image)
        XCTAssertEqual(kind("USB", roles: ["Backup"]), .timeMachine)
        XCTAssertEqual(kind("USB", "hfs", folder: true), .timeMachine)
        XCTAssertEqual(kind(nil), .unknown)
        XCTAssertEqual(kind(""), .unknown)
        XCTAssertEqual(kind("USB", "macfuse"), .unknown)
    }

    private func location(_ path: String, uuid: String? = nil, root: String? = nil) -> MonitorLocation {
        MonitorLocation(id: UUID(), path: path, kind: .customDirectory, isEnabled: true, excludedPaths: [], volumeUUID: uuid, volumeRoot: root)
    }

    private func mounted(_ path: String, _ uuid: String, _ kind: DiskKind = .regular) -> MountedDisk {
        MountedDisk(path: path, name: PathRules.name(of: path), volumeUUID: uuid, kind: kind)
    }

    private func stored(_ path: String, _ uuid: String, id: UUID = UUID(), root: String = "/") -> DatasetRegistry.Dataset {
        .init(id: id, volumeUUID: uuid, root: root, mountPath: path, excludedPaths: [], locationIDs: [])
    }

    func testCapacityOnlyUntilChosenAndForEveryNewVolume() async throws {
        let first = mounted("/Volumes/Example A", "a")
        let newcomer = mounted("/Volumes/Example B", "b")
        let mounts = OSAllocatedUnfairLock(initialState: [MountedDisk.startup, first])
        func open() -> MonitoringCatalog {
            MonitoringCatalog(settingsURL: settings, migrateLegacyDefaults: false, diskAccessProbe: { .denied },
                              mountedDisks: { mounts.withLock { $0 } })
        }
        let catalog = open()
        XCTAssertTrue(catalog.fileLocations.isEmpty)
        XCTAssertFalse(catalog.fileMonitoringRequested)
        let id = try catalog.addLocation(path: "/")
        let root = try XCTUnwrap(catalog.fileLocations.first)
        XCTAssertEqual(catalog.includedDisks(of: root).first?.state, .capacityOnly(.off))
        XCTAssertTrue(catalog.includedLocations.isEmpty)
        XCTAssertNil(catalog.wholeDiskLocation(volumeUUID: "a"))
        try catalog.setIncludesDisk(true, volumeUUID: "a", id: id)
        XCTAssertEqual(catalog.includedLocations.map(\.volumeUUID), ["a"])
        mounts.withLock { $0 = [.startup, first, newcomer] }
        catalog.refreshMountedDisks()
        XCTAssertEqual(catalog.includedLocations.map(\.volumeUUID), ["a"])
        try await close(catalog)

        let moved = mounted("/Volumes/Renamed", "a")
        let replacement = mounted(first.path, "replacement")
        mounts.withLock { $0 = [.startup, moved, newcomer, replacement] }
        let reopened = open()
        XCTAssertEqual(reopened.includedLocations.map(\.path), [moved.path])
        let parent = try reopened.addLocation(path: "/Volumes")
        let location = try XCTUnwrap(reopened.fileLocations.first(where: { $0.id == parent }))
        XCTAssertTrue(reopened.includedDisks(of: location).allSatisfy { $0.state == .capacityOnly(.off) })
        try await close(reopened)
    }

    func testUpgradeFrom180DoesNotEnrollCapacityDisks() async throws {
        // The 0.4.0 schema has neither per-disk choices nor a dataset registry.
        let rootID = UUID(), capacityID = UUID()
        let drive = mounted("/Volumes/Example", "example")
        let old: [String: Any] = [
            "locations": [
                ["id": rootID.uuidString, "path": "/", "kind": "customDirectory",
                 "isEnabled": true, "excludedPaths": ["/private/tmp"]],
                ["id": capacityID.uuidString, "path": drive.path, "kind": "disk", "volumeUUID": "example",
                 "isEnabled": true, "monitorsFiles": false, "excludedPaths": []]
            ],
            "selectedID": rootID.uuidString, "activeIDs": [rootID.uuidString], "fileMonitoringRequested": true,
            "showWindowAtLaunch": false, "calibrationMinutes": 4320, "historyRetentionDays": 7
        ]
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: old).write(to: settings)
        let catalog = MonitoringCatalog(settingsURL: settings, migrateLegacyDefaults: false, diskAccessProbe: { .denied },
                                        mountedDisks: { [.startup, drive] })
        XCTAssertTrue(catalog.fileMonitoringRequested)
        XCTAssertEqual(catalog.selectedID, rootID)
        XCTAssertEqual(catalog.fileLocations.map(\.storageID), [rootID])
        XCTAssertEqual(catalog.fileLocations.first?.excludedPaths, ["/private/tmp"])
        XCTAssertTrue(catalog.includedLocations.isEmpty)
        XCTAssertNil(catalog.wholeDiskLocation(volumeUUID: "example"))
        XCTAssertTrue(catalog.mountedDiskLocations.contains { $0.id == capacityID })
        try await close(catalog)
    }

    func testFailedDiskSettingsDoNotChangeMonitoring() async throws {
        let drive = mounted("/Volumes/Example", "fixture")
        let unknown = mounted("/Volumes/Unknown", "unknown", .unknown)
        let catalog = MonitoringCatalog(settingsURL: settings, migrateLegacyDefaults: false, diskAccessProbe: { .denied },
                                        mountedDisks: { [.startup, drive, unknown] })
        let id = try catalog.addLocation(path: "/", diskOptions: .monitoring("fixture"))
        let root = try XCTUnwrap(catalog.fileLocations.first)
        let previous = try Data(contentsOf: settings)
        var options = LocationDiskOptions(root)
        options.excluded.insert("fixture")
        let change = try XCTUnwrap(catalog.diskExclusion(for: root, options: options))
        // A nonempty directory at the settings URL prevents atomic replacement.
        let manager = FileManager.default
        try manager.removeItem(at: settings)
        try manager.createDirectory(at: settings, withIntermediateDirectories: false)
        try previous.write(to: settings.appendingPathComponent("original"))
        XCTAssertThrowsError(try catalog.excludeDisks(change))
        XCTAssertThrowsError(try catalog.setIncludesDisk(true, volumeUUID: "unknown", id: id))
        XCTAssertFalse(catalog.allowedDisks.contains("unknown"))
        catalog.setExcludedPaths([drive.path], id: id)
        XCTAssertTrue(catalog.scopeSaveFailed)
        XCTAssertEqual(catalog.skippedPaths(of: root), [])
        XCTAssertEqual(catalog.fileLocations, [root])
        XCTAssertEqual(catalog.includedLocations.map(\.path), [drive.path])
        XCTAssertThrowsError(try catalog.addLocation(path: "/", name: "Changed", diskOptions: options))
        XCTAssertThrowsError(try catalog.addLocation(path: base.path))
        XCTAssertEqual(catalog.fileLocations, [root])
        XCTAssertEqual(catalog.selectedID, id)
        XCTAssertEqual(catalog.includedLocations.map(\.path), [drive.path])
        XCTAssertEqual(try Data(contentsOf: settings.appendingPathComponent("original")), previous)
        try manager.removeItem(at: settings)
        try previous.write(to: settings)
        try catalog.excludeDisks(change)
        XCTAssertTrue(catalog.includedLocations.isEmpty)
        try await close(catalog)
        let stored = try JSONDecoder().decode(StoredMonitoringSettings.self, from: Data(contentsOf: settings))
        XCTAssertEqual(stored.locations.first { $0.id == id }?.excludedDisks, ["fixture"])
        XCTAssertNil(stored.allowedDisks)
        let reopened = MonitoringCatalog(settingsURL: settings, migrateLegacyDefaults: false, diskAccessProbe: { .denied },
                                        mountedDisks: { [.startup, drive, unknown] })
        XCTAssertTrue(reopened.includedLocations.isEmpty)
        XCTAssertEqual(reopened.fileLocations.map(\.id), [id])
        try await close(reopened)
    }

    func testRootAndDiskChoicesAreSavedBeforeInclusion() async throws {
        // A disabled monitor and an injected mount list keep this test from scanning the Mac.
        let first = mounted("/Volumes/Example A", UUID().uuidString)
        let second = mounted("/Volumes/Example B", UUID().uuidString)
        let uuid = try XCTUnwrap(second.volumeUUID)
        let mounts = OSAllocatedUnfairLock(initialState: [MountedDisk.startup, first, second])
        func openCatalog() -> MonitoringCatalog {
            MonitoringCatalog(settingsURL: settings, migrateLegacyDefaults: false, diskAccessProbe: { .denied },
                              mountedDisks: { mounts.withLock { $0 } })
        }
        let catalog = openCatalog()
        var options = LocationDiskOptions()
        options.set(true, for: try XCTUnwrap(first.volumeUUID))
        options.excluded.insert(uuid)
        let id = try catalog.addLocation(path: "/", diskOptions: options)
        let root = try XCTUnwrap(catalog.fileLocations.first { $0.id == id })
        XCTAssertEqual(root.path, "/")
        XCTAssertTrue(root.ownsData)
        XCTAssertNil(root.volumeUUID)
        XCTAssertEqual(catalog.includedLocations.map(\.path), [first.path])
        XCTAssertEqual(catalog.includedDisks(of: root).map(\.state), [.monitored, .capacityOnly(.excluded)])
        XCTAssertFalse(catalog.fileMonitoringRequested)
        XCTAssertNil(catalog.model(for: id)?.controller)

        // Editing or cancelling the sheet cannot update the live catalog.
        var draft = LocationDiskOptions(root)
        draft.selected.removeAll()
        draft.excluded.removeAll()
        XCTAssertEqual(catalog.includedLocations.map(\.path), [first.path])
        XCTAssertEqual(try catalog.addLocation(path: "/", name: "My Mac"), id)
        XCTAssertEqual(catalog.fileLocations.first?.excludedDisks, [uuid])
        XCTAssertEqual(catalog.fileLocations.count, 1)
        try await close(catalog)

        let moved = mounted("/Volumes/Renamed", uuid)
        mounts.withLock { $0 = [.startup, first, moved] }
        let reopened = openCatalog()
        let saved = try XCTUnwrap(reopened.fileLocations.first { $0.id == id })
        XCTAssertEqual(reopened.includedLocations.map(\.path), [first.path])
        XCTAssertEqual(reopened.includedDisks(of: saved).first { $0.volumeUUID == uuid }?.exception, .excluded)
        var off = LocationDiskOptions(saved)
        off.set(false, for: try XCTUnwrap(first.volumeUUID))
        let confirmation = try XCTUnwrap(reopened.diskExclusion(for: saved, options: off))
        XCTAssertEqual(confirmation.changes.map(\.disk.path), [first.path])
        XCTAssertEqual(reopened.includedLocations.map(\.path), [first.path])
        try reopened.excludeDisks(confirmation)
        XCTAssertTrue(reopened.includedLocations.isEmpty)
        try reopened.setIncludesDisk(true, volumeUUID: try XCTUnwrap(first.volumeUUID), id: id)
        XCTAssertEqual(reopened.includedLocations.map(\.path), [first.path])
        try reopened.setIncludesDisk(true, volumeUUID: uuid, id: id)
        XCTAssertEqual(Set(reopened.includedLocations.map(\.path)), [first.path, moved.path])
        XCTAssertEqual(try reopened.addLocation(path: "/", diskOptions: draft), id)
        XCTAssertTrue(reopened.includedLocations.isEmpty)
        XCTAssertNil(reopened.model(for: id)?.controller)
        try await close(reopened)
    }

    func testDiskExclusionMustBeConfirmedAgainWhenAnotherLocationTakesOver() async throws {
        let drive = mounted("/Volumes/Archive", "archive")
        let catalog = MonitoringCatalog(settingsURL: settings, migrateLegacyDefaults: false, diskAccessProbe: { .denied },
                                        mountedDisks: { [.startup, drive] })
        let id = try catalog.addLocation(path: "/", diskOptions: .monitoring("archive"))
        let root = try XCTUnwrap(catalog.fileLocations.first { $0.id == id })
        var options = LocationDiskOptions(root)
        options.excluded.insert("archive")
        let pending = try XCTUnwrap(catalog.diskExclusion(for: root, options: options))
        XCTAssertEqual(pending.changes.map(\.monitoring), [.none])
        try catalog.addLocation(path: "/Volumes", diskOptions: .monitoring("archive"))
        XCTAssertThrowsError(try catalog.excludeDisks(pending)) { error in
            XCTAssertEqual(error as? MonitorLocationError, .diskExclusionChanged)
        }
        XCTAssertNil(catalog.fileLocations.first { $0.id == id }?.excludedDisks)
        let updated = try XCTUnwrap(catalog.diskExclusion(for: root, options: options))
        XCTAssertEqual(updated.changes.map(\.monitoring), [.shared])
        try catalog.excludeDisks(updated)
        XCTAssertEqual(catalog.fileLocations.first { $0.id == id }?.excludedDisks, ["archive"])
        XCTAssertEqual(catalog.includedLocations.map(\.path), [drive.path])
        XCTAssertFalse(catalog.fileMonitoringRequested)
        try await close(catalog)
    }

    func testHistoricalFolderUsesTheVolumeThatHeldItAtTheSelectedTime() async throws {
        let old = mounted(disk, UUID().uuidString), current = mounted(disk, UUID().uuidString)
        let oldID = try XCTUnwrap(old.volumeUUID), newID = try XCTUnwrap(current.volumeUUID)
        let log = DiskConnectionLog(base: state), now = Date()
        log.update([old.location.id: old], at: now - 120)
        log.update([:], at: now - 80)
        log.update([current.location.id: current], at: now - 30)
        let data = DatasetRegistry(datasets: [stored(disk, oldID)])
        try JSONEncoder().encode(data).write(to: DatasetRegistry.url(settings: settings))
        let catalog = MonitoringCatalog(settingsURL: settings, migrateLegacyDefaults: false, diskAccessProbe: { .denied },
                                        mountedDisks: { [.startup, current] })
        let outer = try catalog.addLocation(path: base.path, diskOptions: .monitoring(oldID, newID))
        let model = try XCTUnwrap(catalog.model(for: outer))
        let page = catalog.pageDisks(for: model, at: disk + "/photos")
        XCTAssertEqual(page.own.volumeUUID, newID)
        let unknown = await page.forHistory(.point(now - 140))
        XCTAssertNil(unknown, "No disk may claim a path before the first recorded observation")
        let past = await page.forHistory(.point(now - 100))
        let historic = try XCTUnwrap(past)
        XCTAssertEqual(historic.own.volumeUUID, oldID)
        XCTAssertTrue(historic.own.isAway)
        let oldLocation = try XCTUnwrap(catalog.wholeDiskLocation(volumeUUID: oldID))
        XCTAssertTrue(historic.counting.holder === catalog.model(for: oldLocation.id))
        XCTAssertTrue(page.showingOwner(historic.own.id).own.history === historic.own.history)
        XCTAssertFalse(historic.own.history === page.own.history)
        let gap = await page.forHistory(.point(now - 60))
        XCTAssertEqual(gap?.own.volumeUUID, "")
        XCTAssertNil(gap?.counting.holder)
        XCTAssertTrue(gap?.own.model === model)
        let returned = await page.forHistory(.range((now - 100)...(now - 10)))
        XCTAssertEqual(returned?.own.volumeUUID, newID)
        try await close(catalog)
    }

    func testAddingALocationDoesNotStartAnExcludedDisk() async throws {
        try create("first")
        try attach("first")
        let uuid = try XCTUnwrap(RootIdentity.read(disk)?.volumeUUID?.uuidString)
        let catalog = try included(OSAllocatedUnfairLock(initialState: true))
        var options = LocationDiskOptions()
        options.excluded = [uuid]
        let id = try catalog.addLocation(path: base.path, diskOptions: options)
        let started = await catalog.startFolderMonitoring()
        XCTAssertTrue(started)
        XCTAssertTrue(catalog.includedLocations.isEmpty)
        XCTAssertNil(catalog.wholeDiskLocation(volumeUUID: uuid))
        let stored = try DatasetRegistry.load(from: DatasetRegistry.url(settings: settings))
        XCTAssertFalse(stored.datasets.contains { $0.volumeUUID == uuid })
        try catalog.setIncludesDisk(true, volumeUUID: uuid, id: id)
        let running = await eventually(20) {
            guard let owner = catalog.wholeDiskLocation(volumeUUID: uuid) else { return false }
            return catalog.model(for: owner.id)?.canStopMonitoring == true
        }
        XCTAssertTrue(running)
        try await close(catalog)
    }

    func testStateOfEachDisk() {
        var folder = location("/")
        folder.monitoredDisks = ["a", "twin", "away"]
        folder.excludedPaths = ["/Volumes/Skipped"]
        folder.excludedDisks = ["excluded"]
        let inclusion = DiskInclusion(
            mounted: [.startup, mounted("/Volumes/A", "a"), mounted("/Volumes/Image", "image", .image),
                      mounted("/Volumes/TM", "tm", .timeMachine), mounted("/Volumes/Fuse", "fuse", .unknown),
                      mounted("/Volumes/Skipped/Inner", "skipped"), mounted("/Volumes/Excluded", "excluded"),
                      mounted("/Volumes/Twin", "twin"), mounted("/Volumes/Twin 1", "twin")],
            datasets: [stored("/Volumes/Away", "away"), stored("/Volumes/Folder", "folder", root: "/sub"), stored("/Volumes/Twin 1", "twin")])
        func states(_ location: MonitorLocation) -> [String: IncludedDisk.State] {
            Dictionary(inclusion.disks(of: location).map { ($0.path, $0.state) }) { first, _ in first }
        }
        XCTAssertEqual(states(folder), [
            "/Volumes/A": .monitored, "/Volumes/TM": .capacityOnly(.timeMachine),
            "/Volumes/Fuse": .capacityOnly(.unknown), "/Volumes/Skipped/Inner": .capacityOnly(.skippedPath),
            "/Volumes/Excluded": .capacityOnly(.excluded), "/Volumes/Twin": .capacityOnly(.copy), "/Volumes/Twin 1": .monitored,
            "/Volumes/Away": .disconnected,
        ])
        XCTAssertEqual(inclusion.locations(for: [folder]).map(\.path), ["/Volumes/A", "/Volumes/Away", "/Volumes/Twin 1"])
        folder.monitoredDisks?.append(contentsOf: ["fuse", "image"])
        XCTAssertEqual(states(folder)["/Volumes/Fuse"], .monitored)
        XCTAssertNil(states(folder)["/Volumes/Image"])
        folder.monitoredDisks = nil
        XCTAssertEqual(states(folder)["/Volumes/A"], .capacityOnly(.off))
        XCTAssertTrue(inclusion.locations(for: [folder]).isEmpty)

        XCTAssertEqual(states(location("/Volumes/A")), [:], "The own disk is not another one")
        XCTAssertEqual(states(location("/Vol")), [:])
        XCTAssertEqual(inclusion.disks(of: location("/"), below: "/Volumes/Skipped").map(\.path), ["/Volumes/Skipped/Inner"])
    }

    func testEachDiskIsMonitoredOnce() throws {
        let data = UUID()
        var folder = location("/"), other = location("/Volumes")
        folder.monitoredDisks = ["a", "b"]
        other.monitoredDisks = ["a", "b"]
        folder.excludedPaths = ["/Volumes/A/x", "/private"]
        other.excludedPaths = ["/Volumes/A/y"]
        let new = DiskInclusion(mounted: [mounted("/Volumes/A", "a")], datasets: []).locations(for: [folder, other])
        XCTAssertEqual(new.first?.excludedPaths, ["/Volumes/A/x", "/Volumes/A/y"])
        let inclusion = DiskInclusion(mounted: [mounted("/Volumes/A", "a")], datasets: [stored("/Volumes/A", "a", id: data)])
        let both = inclusion.locations(for: [folder, other])
        XCTAssertEqual(both.map(\.storageID), [data])
        XCTAssertEqual(both.first?.excludedPaths, [], "The stored history covers other paths")
        XCTAssertNotEqual(inclusion.locations(for: [folder], removing: [data]).first?.storageID, data)

        // One location is enough to monitor a disk that another one leaves out.
        other.excludedDisks = ["a"]
        XCTAssertEqual(inclusion.locations(for: [folder, other]).count, 1)
        folder.isEnabled = false
        XCTAssertTrue(inclusion.locations(for: [folder, other]).isEmpty)
        folder.isEnabled = true

        var own = location("/Volumes/A", uuid: "a", root: "/")
        own.excludedPaths = ["/Volumes/A/z"]
        XCTAssertTrue(inclusion.locations(for: [folder, own]).isEmpty)
        own.isEnabled = false
        let kept = try XCTUnwrap(inclusion.locations(for: [folder, own]).first)
        XCTAssertEqual(kept.storageID, own.storageID)
        XCTAssertEqual(kept.excludedPaths, own.excludedPaths)
        XCTAssertNotEqual(kept.id, own.id)
    }

    func testSkippedPathsStayWithTheDisk() throws {
        var folder = location("/"), other = location("/Volumes")
        folder.monitoredDisks = ["a", "b"]
        other.monitoredDisks = ["a", "b"]
        folder.excludedPaths = ["/Volumes/A/x", "/Volumes/A/y", "/private"]
        other.excludedPaths = ["/Volumes/A/y"]
        var data = stored("/Volumes/A", "a")
        data.excludedPaths = ["/Volumes/A/x", "/Volumes/A/y"]
        var inclusion = DiskInclusion(mounted: [mounted("/Volumes/A 1", "a"), mounted("/Volumes/A", "b")], datasets: [data])
        func skipped(_ locations: [MonitorLocation]) -> [String: [String]] {
            Dictionary(uniqueKeysWithValues: inclusion.locations(for: locations).map { ($0.path, $0.excludedPaths) })
        }
        // Another disk has the old path now. The service has no recorded rules yet.
        XCTAssertEqual(skipped([folder, other])["/Volumes/A 1"], ["/Volumes/A 1/x", "/Volumes/A 1/y"])
        XCTAssertEqual(skipped([other])["/Volumes/A 1"], ["/Volumes/A 1/x", "/Volumes/A 1/y"], "Turning a location off changes nothing")
        inclusion.rules = ["a": try XCTUnwrap(inclusion.rules(for: "a")), "b": []]
        XCTAssertEqual(inclusion.rules["a"], ["/x", "/y"])

        // The paths on a disk are changed where the disk is now. The location keeps its own.
        XCTAssertEqual(inclusion.skippedPaths(of: folder, among: [folder, other]), ["/Volumes/A 1/x", "/Volumes/A 1/y", "/private"])
        func change(_ location: MonitorLocation, _ paths: [String], _ locations: [MonitorLocation]) -> ([[String]], [String: [String]]) {
            var locations = locations
            let rules = inclusion.changeSkippedPaths(of: location, to: paths, locations: &locations)
            return (locations.map(\.excludedPaths), rules)
        }
        var (own, rules) = change(folder, ["/Volumes/A 1/y", "/Volumes/A 1/z", "/Volumes/A/new", "/private", "/tmp"], [folder, other])
        XCTAssertEqual(own, [(folder.excludedPaths + ["/tmp"]).sorted(), other.excludedPaths])
        XCTAssertEqual(rules, ["a": ["/y", "/z"], "b": ["/new"]])

        // A location for the whole disk keeps them itself, also while it is off.
        var whole = location("/Volumes/A", uuid: "a", root: "/")
        whole.excludedPaths = ["/Volumes/A/own"]
        whole.isEnabled = false
        XCTAssertEqual(skipped([folder, whole])["/Volumes/A 1"], ["/Volumes/A 1/own"])
        (own, rules) = change(folder, ["/Volumes/A 1/own", "/Volumes/A 1/z", "/private"], [folder, whole])
        XCTAssertEqual(own, [folder.excludedPaths, ["/Volumes/A/own", "/Volumes/A/z"]])
        XCTAssertEqual(rules, inclusion.rules)

        // A disk inside another one.
        whole.path = "/Volumes/A 1"
        whole.isEnabled = true
        inclusion.mounted.append(mounted("/Volumes/A 1/inner", "inner"))
        inclusion.rules["inner"] = []
        (own, rules) = change(whole, ["/Volumes/A 1/inner/x", "/Volumes/A 1/w"], [whole])
        XCTAssertEqual(own, [["/Volumes/A 1/w"]])
        XCTAssertEqual(rules["inner"], ["/x"])

        // Two disks had the same path. A connected one is meant alone.
        for (here, gone) in [("p", "q"), ("q", "p")] {
            inclusion = DiskInclusion(mounted: [mounted("/Volumes/U", here)], datasets: [stored("/Volumes/U", here), stored("/Volumes/U", gone)],
                                      rules: [here: ["/both"], gone: ["/both", "/old"]])
            XCTAssertEqual(inclusion.skippedPaths(of: other, among: [other]), ["/Volumes/A/y", "/Volumes/U/both"])
            rules = change(other, ["/Volumes/A/y", "/Volumes/U/new"], [other]).1
            XCTAssertEqual(rules, [here: ["/new"], gone: ["/both", "/old"]])
            inclusion.mounted = []
            rules = change(other, ["/Volumes/A/y", "/Volumes/U/both", "/Volumes/U/old", "/Volumes/U/new"], [other]).1
            XCTAssertEqual(rules, [here: ["/both", "/new"], gone: ["/both", "/new", "/old"]])
        }
    }

    func testLocationWithoutItsFolderOnTheDiskIsNotRegistered() {
        var registry = DatasetRegistry()
        registry.update([location("/Volumes/A/work", uuid: "a")], removing: [])
        XCTAssertTrue(registry.datasets.isEmpty)
    }

    func testOwnDiskAndTheOnesBelow() {
        let inclusion = DiskInclusion(
            mounted: [.startup, mounted("/Volumes/sample", "sample"), mounted("/Volumes/sample/inner", "inner"), mounted("/Users/example/mnt", "mnt")],
            datasets: [stored("/Volumes/away", "away")])
        let root = location("/"), big = location("/Volumes/sample", uuid: "sample", root: "/"), away = location("/Volumes/away", uuid: "away", root: "/")
        let rows: [(MonitorLocation, String, String?, [String])] = [
            (root, "/", nil, ["mnt", "away", "sample", "inner"]), (root, "/Users", nil, ["mnt"]), (root, "/Users/other", nil, []),
            (root, "/Volumes", nil, ["away", "sample", "inner"]), (root, "/Volumes/sample", "sample", ["inner"]), (root, "/Volumes/sample0", nil, []),
            (big, "/Volumes/sample", "sample", ["inner"]), (big, "/Volumes/sample/inner", "inner", []), (big, "/Volumes/sample/other", "sample", []),
            (away, "/Volumes/away", "away", []), (away, "/Volumes/away/sub", "away", []),
        ]
        for (location, folder, own, others) in rows {
            XCTAssertEqual(inclusion.ownDisk(of: location, at: folder).volumeUUID, own, "\(location.path) at \(folder)")
            XCTAssertEqual(inclusion.disks(of: location, below: folder).map(\.volumeUUID), others, "\(location.path) at \(folder)")
        }
    }

    func testSecondDiskInTheBox() throws {
        func disk(_ name: String, available: Int64?, away: Bool = false) -> DiskReading {
            let folder = base.appendingPathComponent(name)
            let history = VolumeHistoryModel(diagnostics: VolumeDiagnostics(url: folder.appendingPathComponent("log"), historyDirectory: folder, mountPath: "/none"))
            if let available {
                let sample = VolumeCapacitySample(date: Date(), available: available, used: [:], capacity: 1_000_000_000)
                history.update([.hour: VolumeCapacityReport(from: Date(), latest: sample, latestOccupiedBytes: nil, occupiedChange: nil,
                                                           availableChange: nil, usedChanges: [:], segments: [], complete: true)], historyStart: nil)
            }
            return DiskReading(name: name, path: "/Volumes/" + name, volumeUUID: name, history: history, included:
                .init(volumeUUID: name, name: name, path: "/Volumes/" + name, isMounted: !away, exception: nil), model: nil)
        }
        let disks = [disk("New", available: nil), disk("Full", available: 100_000_000), disk("Empty", available: 900_000_000),
                     disk("Away", available: 1, away: true)]
        XCTAssertEqual(DiskReading.second(of: disks, choice: .automatic)?.name, "Full")
        XCTAssertNil(DiskReading.second(of: disks, choice: .hidden))
        XCTAssertNil(DiskReading.second(of: [], choice: .automatic))
        let away = try XCTUnwrap(DiskReading.second(of: disks, choice: .volume("Away")))
        XCTAssertEqual(away.shortReading(in: .simplifiedChinese), "未连接")
        XCTAssertEqual(away.reading(in: .english), "Not Connected")
        XCTAssertNil(DiskReading.second(of: disks, choice: .volume("Gone")), "Another disk is not shown instead")
        XCTAssertTrue(disks[1].reading(in: .simplifiedChinese).hasSuffix("已用 90%"), disks[1].reading(in: .simplifiedChinese))

        for choice in [SecondDisk.automatic, .hidden, .volume("Full")] {
            var preferences = LocationViewPreferences()
            preferences.secondDisk = choice
            let decoded = try JSONDecoder().decode(LocationViewPreferences.self, from: JSONEncoder().encode(preferences))
            XCTAssertEqual(decoded, preferences)
        }
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(LocationViewPreferences())) as? [String: Any])
        old["secondDisk"] = nil
        XCTAssertEqual(try JSONDecoder().decode(LocationViewPreferences.self, from: JSONSerialization.data(withJSONObject: old)).secondDisk, .automatic)
    }

    // MARK: - Connections

    func testConnectionsAreRecorded() throws {
        let id = UUID(), start = Date(timeIntervalSince1970: 1_800_000_000)
        let disk = mounted("/Volumes/A", "a"), moved = mounted("/Volumes/B", "a")
        var log = DiskConnectionLog(base: base)
        log.update([id: disk], polling: 30, at: start)
        log.update([id: disk], polling: 30, at: start + 10)
        XCTAssertEqual(log.entries(for: id), [.init(event: .connected, time: start, isFirstSight: true, path: "/Volumes/A", name: "A")])
        log.update([:], polling: 30, at: start + 20)
        log.update([id: moved], polling: 30, at: start + 30)
        // Asleep in between.
        log.update([:], polling: 30, at: start + 500)
        XCTAssertEqual(log.entries(for: id).dropFirst(), [
            .init(event: .disconnected, time: start + 20, path: "/Volumes/A", name: "A"),
            .init(event: .connected, time: start + 30, path: "/Volumes/B", name: "B"),
            .init(event: .disconnected, time: start + 500, since: start + 30, path: "/Volumes/B", name: "B"),
        ])

        // A change while nothing ran is dated by the last capacity sample.
        let samples = base.appendingPathComponent("VolumeHistory")
        try FileManager.default.createDirectory(at: samples, withIntermediateDirectories: true)
        let sample = samples.appendingPathComponent("1.bin")
        try Data([1]).write(to: sample)
        try FileManager.default.setAttributes([.modificationDate: start + 600], ofItemAtPath: sample.path)
        log = DiskConnectionLog(base: base)
        log.update([id: disk], at: start + 900)
        XCTAssertEqual(log.entries(for: id).last, .init(event: .connected, time: start + 900, since: start + 600, path: "/Volumes/A", name: "A"))
        log = DiskConnectionLog(base: base)
        log.update([id: disk], at: start + 1000)
        XCTAssertEqual(log.entries(for: id).count, 5, "Nothing changed")

        // A disk that was never seen came while nothing ran.
        let new = UUID()
        log = DiskConnectionLog(base: base)
        log.update([id: disk, new: mounted("/Volumes/N", "n")], at: start + 1100)
        XCTAssertEqual(log.entries(for: new), [.init(event: .connected, time: start + 1100, since: start + 600, path: "/Volumes/N", name: "N")])

        // A line that was cut off does not hide the others.
        let file = base.appendingPathComponent("DiskHistory/\(id.uuidString)/\(DiskConnectionLog.fileName)")
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"event":"conn"#.utf8))
        try handle.close()
        XCTAssertEqual(DiskConnectionLog(base: base).entries(for: id).count, 5)
    }

    // MARK: - Window

    private func included(_ present: OSAllocatedUnfairLock<Bool>, access: DiskAccessStatus = .granted, at mount: String? = nil) throws -> MonitoringCatalog {
        let path = mount ?? disk, uuid = try XCTUnwrap(RootIdentity.read(path)?.volumeUUID?.uuidString)
        return MonitoringCatalog(settingsURL: settings, migrateLegacyDefaults: false, diskAccessProbe: { access },
                                 recheckDelay: .milliseconds(5), mountedDisks: {
            present.withLock { $0 } ? [.startup, MountedDisk(path: path, name: "FIRST", volumeUUID: uuid)] : [.startup]
        }, allowsDiskImages: true)
    }

    private func change(_ model: IndexViewModel) -> Int64 {
        model.activity?.report(directory: disk, interval: 3600).net ?? 0
    }

    func testStartupDiskKeepsItsCapacityHistory() async throws {
        try write("inside", bytes: 1_000, on: "folder")
        let catalog = catalog()
        _ = try catalog.addLocation(path: base.path)
        let shown = catalog.disks(of: catalog.fileLocations[0], at: base.path).own
        let published = await eventually(15) { shown.history.reports[.hour]?.latest.capacity != nil }
        XCTAssertTrue(published)
        XCTAssertTrue(catalog.selectedVolumeHistory === shown.history)
        catalog.diagnosticsEnabled = true
        try await close(catalog)

        // The sampler of the startup disk also writes the log if it was on before.
        let log = settings.deletingLastPathComponent().appendingPathComponent("Diagnostics/volume-capacity.jsonl")
        try? FileManager.default.removeItem(at: log)
        let next = self.catalog()
        let logged = await eventually(15) { (try? String(contentsOf: log, encoding: .utf8))?.contains("availableBytes") == true }
        XCTAssertTrue(logged)
        try await close(next)
    }

    /// The stream of the folder reports the files of the disk as well.
    func testFilesOfADiskDoNotCountForTheFolderAroundIt() async throws {
        try create("first")
        try attach("first")
        try write("known/inside", bytes: 100_000)
        try write("outside", bytes: 200_000, on: "folder")
        let present = OSAllocatedUnfairLock(initialState: true)
        let catalog = try included(present)
        let id = try catalog.addLocation(path: base.path, diskOptions: .monitoring(try XCTUnwrap(RootIdentity.read(disk)?.volumeUUID?.uuidString)))
        let monitoring = await catalog.startFolderMonitoring()
        XCTAssertTrue(monitoring)
        let outer = try XCTUnwrap(catalog.model(for: id)), inner = try XCTUnwrap(catalog.model(for: catalog.includedLocations[0].id))
        let ready = await eventually(15) { inner.canStopMonitoring && outer.canStopMonitoring }
        XCTAssertTrue(ready)
        func record(_ name: String) -> FileMetadata? { outer.controller?.withStore { $0.record(at: base.path + "/" + name) } }

        try write("known/new", bytes: 300_000)
        try write("folder/deep/new", bytes: 300_000)
        let seen = await eventually(15) { change(inner) >= 600_000 }
        XCTAssertTrue(seen)
        try FileManager.default.removeItem(atPath: disk + "/known/new")
        let removed = await eventually(15) { change(inner) < 400_000 }
        XCTAssertTrue(removed)
        try write("after", bytes: 400_000, on: "folder")
        let followed = await eventually(15) { record("folder/after") != nil }
        XCTAssertTrue(followed)
        // Folders with new or removed files are read again a second later.
        try await Task.sleep(for: .milliseconds(1_500))
        for name in ["disk/known", "disk/known/new", "disk/folder", "disk/folder/deep", "disk/folder/deep/new"] {
            XCTAssertNil(record(name), name)
        }
        XCTAssertNotNil(record("disk"))

        // Earlier versions have added such files.
        var scanner = DirectoryScanner(excludedPaths: [])
        let foreign = try XCTUnwrap(scanner.metadata(at: disk + "/known"))
        XCTAssertEqual(outer.controller?.withStore { $0.apply(foreign) }, true)
        XCTAssertNotNil(record("disk/known"))
        outer.controller?.process([FileSystemEvent(path: disk, flags: 0, eventID: 0)])
        let cleaned = await eventually(15) { record("disk/known") == nil }
        XCTAssertTrue(cleaned)

        // A disk that arrives while its new folder waits to be scanned.
        scanner.indexRoot = base.path
        XCTAssertEqual(try scanner.buildReplacementIndex(root: disk).index.recordCount, 1)
        scanner.indexRoot = disk
        XCTAssertGreaterThan(try scanner.buildReplacementIndex(root: disk + "/known").index.recordCount, 1)

        // The folder below the mount point belongs to it once the disk is gone.
        try detach()
        try write("plain", bytes: 50_000)
        let plain = await eventually(15) { record("disk/plain") != nil }
        XCTAssertTrue(plain)
        present.withLock { $0 = false }
        catalog.refreshMountedDisks()
        let disconnected = await eventually(15) { inner.canStartMonitoring }
        XCTAssertTrue(disconnected)
        let historical = await catalog.pageDisks(for: outer, at: disk).forHistory(.point(Date()))
        let folder = try XCTUnwrap(historical)
        XCTAssertTrue(folder.own.model === outer)
        XCTAssertNil(folder.counting.holder)
        let local = await folder.counting.queries.directoryTotals(at: disk)
        XCTAssertEqual(local, try totals(at: disk))
        XCTAssertGreaterThan(try XCTUnwrap(local).allocatedSize, 0)
        try await close(catalog)
    }

    func testDiskBelowALocationIsMonitoredSeparately() async throws {
        try create("first")
        try attach("first")
        try write("inside", bytes: 500_000)
        try write("outside", bytes: 200_000, on: "folder")
        let present = OSAllocatedUnfairLock(initialState: true)
        let catalog = try included(present)
        let id = try catalog.addLocation(path: base.path, diskOptions: .monitoring(try XCTUnwrap(RootIdentity.read(disk)?.volumeUUID?.uuidString)))
        let monitoring = await catalog.startFolderMonitoring()
        XCTAssertTrue(monitoring)

        let other = try XCTUnwrap(catalog.includedLocations.first)
        XCTAssertEqual(other.path, disk)
        XCTAssertEqual(catalog.fileLocations.map(\.id), [id])
        let outer = try XCTUnwrap(catalog.model(for: id)), inner = try XCTUnwrap(catalog.model(for: other.id))
        let ready = try await eventually(15) {
            try inner.canStopMonitoring && outer.canStopMonitoring && inner.recordsCount == DirectoryScanner().scan(root: disk).records.count
        }
        XCTAssertTrue(ready, inner.statusText)
        let datasets = try DatasetRegistry.load(from: DatasetRegistry.url(settings: settings)).datasets
        XCTAssertEqual(Set(datasets.map(\.id)), [id, other.storageID])
        let saved = try JSONDecoder().decode(StoredMonitoringSettings.self, from: Data(contentsOf: settings))
        XCTAssertFalse(saved.locations.contains { $0.id == other.id })
        XCTAssertEqual(saved.locations.first { $0.id == id }?.monitoredDisks, [try XCTUnwrap(other.volumeUUID)])

        // The list of the folder around it shows its own numbers.
        try write("change", bytes: 300_000)
        let changed = await eventually(15) { change(inner) >= 300_000 }
        XCTAssertTrue(changed)
        let shown = catalog.disks(of: catalog.fileLocations[0], at: base.path)
        XCTAssertNil(shown.own.included)
        XCTAssertTrue(shown.own.history === catalog.selectedVolumeHistory)
        XCTAssertEqual(shown.others.map(\.path), [disk])
        XCTAssertTrue(shown.others.first?.model === inner)
        catalog.summarize(shown.others, as: ChangeSummary(interval: .hour, byPath: false))
        let summarized = await eventually(15) { inner.summaryChangeBytes == change(inner) && inner.totals == inner.controller?.withStore { $0.totals(at: disk) } }
        XCTAssertTrue(summarized, "\(inner.summaryChangeBytes ?? -1)")
        XCTAssertTrue(catalog.disks(of: catalog.fileLocations[0], at: base.path + "/folder").others.isEmpty)
        catalog.summarize([], as: ChangeSummary(interval: .hour, byPath: false))
        XCTAssertNil(inner.summaryChangeBytes)

        // Leaving the disk out keeps its data.
        let folder = try XCTUnwrap(catalog.fileLocations.first { $0.id == id })
        var options = LocationDiskOptions(folder)
        options.excluded.insert(try XCTUnwrap(other.volumeUUID))
        let confirmation = try XCTUnwrap(catalog.diskExclusion(for: folder, options: options))
        XCTAssertEqual(confirmation.changes.map(\.monitoring), [.none])
        XCTAssertTrue(catalog.includedLocations.contains { $0.storageID == other.storageID })
        let parentSession = outer.sessionID
        try catalog.excludeDisks(confirmation)
        XCTAssertEqual(outer.sessionID, parentSession)
        XCTAssertEqual(catalog.fileLocations.first?.excludedPaths, folder.excludedPaths)
        XCTAssertTrue(catalog.includedLocations.isEmpty)
        let row = try XCTUnwrap(catalog.includedDisks(of: catalog.fileLocations[0]).first)
        XCTAssertEqual(row.state, .capacityOnly(.excluded))
        XCTAssertTrue(catalog.canRemoveData(of: row))
        try write("unseen", bytes: 100_000)
        try catalog.setIncludesDisk(true, volumeUUID: other.volumeUUID!, id: id)
        let again = try XCTUnwrap(catalog.includedLocations.first)
        XCTAssertEqual(again.storageID, other.storageID)
        let next = try XCTUnwrap(catalog.model(for: again.id))
        let resumed = await eventually(15) { next.canStopMonitoring && change(next) >= 400_000 }
        XCTAssertTrue(resumed, "\(next.statusText) \(change(next))")

        // Disconnected, it keeps its results and shows up as such.
        try detach()
        present.withLock { $0 = false }
        catalog.refreshMountedDisks()
        let away = await eventually(15) { next.canStartMonitoring }
        XCTAssertTrue(away)
        XCTAssertEqual(catalog.includedDisks(of: catalog.fileLocations[0]).map(\.state), [.disconnected])
        XCTAssertTrue(FileManager.default.fileExists(atPath: state.appendingPathComponent("locations/\(other.storageID.uuidString).shidx").path))
        XCTAssertTrue(outer.canStopMonitoring)

        // Its data can be removed. The disk is a new one afterwards.
        catalog.removeData(of: try XCTUnwrap(catalog.includedDisks(of: catalog.fileLocations[0]).first))
        XCTAssertTrue(catalog.includedLocations.isEmpty)
        XCTAssertTrue(catalog.includedDisks(of: catalog.fileLocations[0]).isEmpty)
        let removed = await eventually(15) {
            !FileManager.default.fileExists(atPath: self.state.appendingPathComponent("locations/\(other.storageID.uuidString).shidx").path)
        }
        XCTAssertTrue(removed)
        let log = DiskConnectionLog(base: state).entries(for: MountedDisk(path: disk, name: nil, volumeUUID: other.volumeUUID).location.id)
        XCTAssertEqual(log.map(\.event), [.connected, .disconnected])
        try await close(catalog)
        let index = try SnapshotStore().load(from: state.appendingPathComponent("locations/\(id.uuidString).shidx"), expectedRoot: base.path)
        XCTAssertNotNil(index.store.totals(at: base.path + "/folder"))
        XCTAssertNil(index.store.record(at: disk + "/inside"))
    }

    /// The same data serves a disk that is included and one that is a location itself.
    func testIncludedDiskBecomesALocationAndBack() async throws {
        try create("first")
        try attach("first")
        try write("file", bytes: 200_000)
        let catalog = try included(.init(initialState: true))
        let id = try catalog.addLocation(path: base.path, diskOptions: .monitoring(try XCTUnwrap(RootIdentity.read(disk)?.volumeUUID?.uuidString)))
        let monitoring = await catalog.startFolderMonitoring()
        XCTAssertTrue(monitoring)
        let first = try XCTUnwrap(catalog.includedLocations.first), model = try XCTUnwrap(catalog.model(for: first.id))
        let ready = await eventually(15) { model.canStopMonitoring && model.recordsCount >= 2 }
        XCTAssertTrue(ready)
        try write("change", bytes: 300_000)
        let changed = await eventually(15) { change(model) >= 300_000 }
        XCTAssertTrue(changed)

        let own = try catalog.addLocation(path: disk)
        XCTAssertTrue(catalog.includedLocations.isEmpty)
        XCTAssertEqual(catalog.fileLocations.first { $0.id == own }?.storageID, first.storageID)
        let direct = try XCTUnwrap(catalog.model(for: own))
        let continued = await eventually(15) { direct.canStopMonitoring && change(direct) >= 300_000 }
        XCTAssertTrue(continued, "\(direct.statusText) \(direct.errorMessage ?? "") \(change(direct))")

        let removal = catalog.removal(of: try XCTUnwrap(catalog.fileLocations.first { $0.id == own }))
        XCTAssertEqual(removal.includedBy, base.path)
        XCTAssertFalse(removal.standard.deletesData)
        XCTAssertNil(removal.stopping)
        try catalog.removeLocation(removal)
        XCTAssertEqual(catalog.includedLocations.map(\.storageID), [first.storageID])
        let back = try XCTUnwrap(catalog.model(for: first.id))
        let kept = await eventually(15) { back.canStopMonitoring && change(back) >= 300_000 }
        XCTAssertTrue(kept, "\(back.statusText) \(back.errorMessage ?? "") \(change(back))")

        // A skipped path on the disk belongs to its data as well.
        let folder = try XCTUnwrap(catalog.fileLocations.first { $0.id == id })
        XCTAssertEqual(catalog.locationsCleared(byExcluding: [disk + "/sub"], of: folder).map(\.id), [first.id])
        XCTAssertEqual(catalog.locationsCleared(byExcluding: [base.path + "/folder"], of: folder).map(\.id), [id])
        catalog.setExcludedPaths([disk], id: id)
        XCTAssertTrue(catalog.includedLocations.isEmpty)
        try await close(catalog)
    }

    /// A folder location with the disk below it, both monitored, and a recorded change on the disk.
    private func monitored(_ present: OSAllocatedUnfairLock<Bool>, skipping: [String] = []) async throws -> (MonitoringCatalog, UUID, MonitorLocation) {
        try create("first")
        try attach("first")
        try write("file", bytes: 200_000)
        try write("skip/hidden", bytes: 100_000)
        let catalog = try included(present)
        let id = try catalog.addLocation(path: base.path, diskOptions: .monitoring(try XCTUnwrap(RootIdentity.read(disk)?.volumeUUID?.uuidString)))
        catalog.setExcludedPaths(skipping, id: id)
        let monitoring = await catalog.startFolderMonitoring()
        XCTAssertTrue(monitoring)
        let other = try XCTUnwrap(catalog.includedLocations.first), model = try XCTUnwrap(catalog.model(for: other.id))
        let ready = await eventually(15) { model.canStopMonitoring && model.recordsCount >= 2 }
        XCTAssertTrue(ready)
        try write("change", bytes: 300_000)
        let changed = await eventually(15) { change(model) >= 300_000 }
        XCTAssertTrue(changed)
        return (catalog, id, other)
    }

    private func assertContinues(_ catalog: MonitoringCatalog, _ id: UUID, line: UInt = #line) async throws {
        let model = try XCTUnwrap(catalog.model(for: id), line: line)
        let kept = await eventually(15) { model.canStopMonitoring && change(model) >= 300_000 }
        XCTAssertTrue(kept, "\(model.statusText) \(model.errorMessage ?? "") \(change(model))", line: line)
        XCTAssertNil(model.controller?.withStore { $0.record(at: disk + "/skip/hidden") }, line: line)
    }

    func testSkippedPathsAndHistoryPassBetweenLocations() async throws {
        let (catalog, _, first) = try await monitored(.init(initialState: true), skipping: [disk + "/skip"])
        XCTAssertEqual(first.excludedPaths, [disk + "/skip"])
        let own = try catalog.addLocation(path: disk)
        XCTAssertEqual(catalog.fileLocations.first { $0.id == own }?.excludedPaths, [disk + "/skip"])
        try await assertContinues(catalog, own)

        // Turned off and on again, the included disk has to close the data first.
        catalog.setLocationEnabled(false, id: own)
        let between = try XCTUnwrap(catalog.includedLocations.first)
        try await assertContinues(catalog, between.id)
        catalog.setLocationEnabled(true, id: own)
        XCTAssertTrue(catalog.includedLocations.isEmpty)
        try await assertContinues(catalog, own)

        try catalog.removeLocation(own)
        XCTAssertEqual(catalog.includedLocations.first?.excludedPaths, [disk + "/skip"])
        try await assertContinues(catalog, first.id)
        let folder = try XCTUnwrap(catalog.fileLocations.first)
        XCTAssertEqual(catalog.skippedPaths(of: folder), [disk + "/skip"])
        XCTAssertEqual(catalog.locationsCleared(byExcluding: [disk + "/skip", disk + "/other"], of: folder).map(\.id), [first.id])
        XCTAssertEqual(catalog.locationsCleared(byExcluding: [], of: folder).map(\.id), [first.id])
        try await close(catalog)
        let reopened = try included(.init(initialState: true))
        XCTAssertEqual(reopened.includedLocations.first?.excludedPaths, [disk + "/skip"])
        try await close(reopened)
    }

    func testDataOfADiskIsRemovedWithItsLastLocation() async throws {
        let present = OSAllocatedUnfairLock(initialState: true)
        let (catalog, id, first) = try await monitored(present)
        let index = catalog.snapshotURL(for: first.storageID)

        let saved = await eventually(15) { FileManager.default.fileExists(atPath: index.path) }
        XCTAssertTrue(saved)

        // Only an explicit addition creates a separate location with the shared data.
        let added = try catalog.addLocation(path: disk)
        XCTAssertEqual(catalog.selectedID, added)
        try detach()
        present.withLock { $0 = false }
        catalog.refreshMountedDisks()
        let opened = try XCTUnwrap(catalog.fileLocations.first { $0.id == catalog.selectedLocation.id })
        XCTAssertEqual(opened.volumeUUID, first.volumeUUID)
        XCTAssertEqual(opened.storageID, first.storageID)
        let ownRemoval = catalog.removal(of: opened)
        XCTAssertTrue(ownRemoval.standard.keepsIndex)
        try catalog.removeLocation(ownRemoval)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(FileManager.default.fileExists(atPath: index.path))

        let folder = try XCTUnwrap(catalog.fileLocations.first { $0.id == id })
        let lastRemoval = catalog.removal(of: folder)
        XCTAssertFalse(lastRemoval.standard.keepsIndex)
        XCTAssertEqual(lastRemoval.standard.disksToRemove.map(\.volumeUUID), [first.volumeUUID])
        try catalog.removeLocation(lastRemoval)
        let removed = await eventually(15) { !FileManager.default.fileExists(atPath: index.path) }
        XCTAssertTrue(removed)
        XCTAssertTrue(try DatasetRegistry.load(from: DatasetRegistry.url(settings: settings)).datasets.isEmpty)
        try await close(catalog)
    }

    func testMountedFolderStaysInTheEnclosingBrowser() async throws {
        try create("first")
        try attach("first", at: "Volumes/USB")
        try write("photos/needle-inside", bytes: 300_000, on: "Volumes/USB")
        try write("needle-local", bytes: 100_000, on: "Volumes/A")
        try write("large", bytes: 1_000_000, on: "Volumes/Z")
        let volumes = base.path + "/Volumes", mount = volumes + "/USB", photos = mount + "/photos"
        let present = OSAllocatedUnfairLock(initialState: true)
        let catalog = try included(present, at: mount)
        let id = try catalog.addLocation(path: base.path, diskOptions: .monitoring(try XCTUnwrap(RootIdentity.read(mount)?.volumeUUID?.uuidString)))
        let started = await catalog.startFolderMonitoring()
        XCTAssertTrue(started)
        let model = try XCTUnwrap(catalog.model(for: id))
        let disk = try XCTUnwrap(catalog.includedLocations.first)
        let owner = try XCTUnwrap(catalog.model(for: disk.id))
        model.confirmLargeDirectory = { _, _ in XCTFail("Unexpected large directory"); return false }
        let ready = await eventually(15) { model.hasDirectoryContents && owner.recordsCount > 0 && owner.canStopMonitoring }
        XCTAssertTrue(ready)
        let ownTotals = model.totals, ownRecords = model.recordsCount
        let local = try XCTUnwrap(model.results.first { $0.id == volumes }?.totals)
        var scope: DiskScope { catalog.pageDisks(for: model, at: model.currentDirectoryPath).counting }
        func checkLocation(_ path: String, line: UInt = #line) {
            XCTAssertEqual(model.currentDirectoryPath, path, line: line)
            XCTAssertEqual(model.rootPath, base.path, line: line)
            XCTAssertEqual(catalog.selectedID, id, line: line)
            XCTAssertTrue(catalog.currentModel === model, line: line)
            XCTAssertEqual(catalog.fileLocations.map(\.id), [id], line: line)
            XCTAssertEqual(catalog.includedLocations.map(\.id), [disk.id], line: line)
            XCTAssertEqual(owner.currentDirectoryPath, mount, line: line)
            XCTAssertEqual(model.totals, ownTotals, line: line)
            XCTAssertEqual(model.recordsCount, ownRecords, line: line)
        }
        XCTAssertFalse(scope.listing().rows.contains { $0.id == mount })
        XCTAssertEqual(scope.listing().rows.first { $0.id == volumes }?.totals, local)
        model.includesOtherDisks = true
        XCTAssertNil(scope.listing().mounts[mount])
        XCTAssertEqual(scope.listing().rows.first { $0.id == volumes }?.totals, local + owner.totals)
        XCTAssertEqual(scope.rows(model.results).first { $0.id == volumes }?.totals, local + owner.totals)
        XCTAssertEqual(scope.totals(model.currentDirectoryTotals), ownTotals + owner.totals)
        let details = await model.indexedDirectoryTotals(at: volumes)
        XCTAssertEqual(details, local + owner.totals)

        model.openDirectory(volumes)
        await model.waitForContent()
        checkLocation(volumes)
        XCTAssertEqual(scope.listing().rows.map(\.id), [volumes + "/Z", mount, volumes + "/A"])
        model.sort(by: .name)
        await model.waitForContent()
        XCTAssertEqual(scope.listing().rows.map(\.id), [volumes + "/A", mount, volumes + "/Z"])
        model.sort(by: .logical)
        await model.waitForContent()
        XCTAssertEqual(scope.listing().rows.map(\.id), [volumes + "/Z", mount, volumes + "/A"])
        model.includesOtherDisks = false
        let row = try XCTUnwrap(scope.listing().rows.first { $0.id == mount })
        XCTAssertEqual(row.totals, owner.totals)
        XCTAssertEqual(scope.totals(model.currentDirectoryTotals), local)
        model.select(row.metadata)
        await model.waitForContent()
        checkLocation(mount)
        XCTAssertTrue(model.results.contains { $0.id == photos })
        XCTAssertEqual(model.currentDirectoryTotals, owner.totals)
        model.openDirectory(photos)
        await model.waitForContent()
        checkLocation(photos)
        XCTAssertEqual(model.results.map(\.id), [photos + "/needle-inside"])

        model.searchScope = .directory
        model.query = "needle"
        model.refresh()
        await model.waitForContent()
        XCTAssertEqual(model.results.map(\.id), [photos + "/needle-inside"])
        let inside = try XCTUnwrap(model.results.first)
        model.searchScope = .location
        model.refresh()
        await model.waitForContent()
        XCTAssertEqual(model.results.map(\.id), [volumes + "/A/needle-local"])
        model.open(inside)
        await model.waitForContent()
        checkLocation(photos)
        XCTAssertEqual(model.locatedPath, inside.id)
        XCTAssertEqual(model.query, "")
        model.goToParent()
        await model.waitForContent()
        checkLocation(mount)
        model.goToParent()
        await model.waitForContent()
        checkLocation(volumes)
        model.goBack()
        await model.waitForContent()
        checkLocation(mount)
        model.goForward()
        await model.waitForContent()
        checkLocation(volumes)

        // Locate a match reached from the enclosing disk, then lose the volume.
        model.locate(inside.metadata)
        await model.waitForContent()
        checkLocation(photos)
        XCTAssertEqual(model.locatedPath, inside.id)
        try detach("Volumes/USB")
        present.withLock { $0 = false }
        catalog.refreshMountedDisks()
        await model.waitForContent()
        XCTAssertEqual(model.currentDirectoryPath, volumes)
        XCTAssertFalse(model.directoryHistory.paths.contains { PathRules.contains($0, under: mount) })
        XCTAssertNil(model.mountedIndex(at: photos))
        XCTAssertNil(model.locatedPath)
        XCTAssertTrue(scope.listing().mounts.isEmpty)
        XCTAssertEqual(catalog.selectedID, id)
        XCTAssertEqual(catalog.fileLocations.map(\.id), [id])
        try await close(catalog)
    }

    func testExplicitLocationAndMountHaveIndependentBrowsingHistory() async throws {
        try create("first")
        try attach("first")
        try write("albums/photo", bytes: 400_000)
        try write("movies/clip", bytes: 700_000)
        try write("local", bytes: 50_000, on: "folder")
        let catalog = try included(.init(initialState: true))
        let volume = try catalog.addLocation(path: disk)
        let enclosing = try catalog.addLocation(path: base.path)
        let started = await catalog.startFolderMonitoring()
        XCTAssertTrue(started)
        let parent = try XCTUnwrap(catalog.model(for: enclosing))
        let owner = try XCTUnwrap(catalog.model(for: volume))
        let ready = await eventually(15) { parent.hasDirectoryContents && owner.canStopMonitoring && owner.recordsCount > 0 }
        XCTAssertTrue(ready)
        catalog.select(volume)
        owner.openDirectory(disk + "/albums")
        await owner.waitForContent()
        let oldView = owner.viewPreferences
        let session = owner.sessionID
        catalog.select(enclosing)
        parent.includesOtherDisks = true
        await parent.waitForContent()
        var scope: DiskScope { catalog.pageDisks(for: parent, at: parent.currentDirectoryPath).counting }
        XCTAssertEqual(scope.listing().rows.filter { $0.id == disk }.count, 1)
        XCTAssertTrue(scope.mounts[disk]?.model === owner)
        catalog.summarize(scope.mergeable, as: .init(interval: parent.changeInterval, byPath: false, merged: true))
        try write("movies/new", bytes: 250_000)
        let changed = await eventually(15) { (owner.summaryChangeBytes ?? 0) >= 250_000 }
        XCTAssertTrue(changed)
        parent.sort(by: .change)
        await parent.waitForContent()
        XCTAssertEqual(scope.listing().rows.first?.id, disk)
        XCTAssertEqual(scope.listing().changes[disk], owner.summaryChangeBytes)
        parent.sort(by: .change)
        XCTAssertEqual(scope.listing().rows.last?.id, disk)
        parent.openDirectory(disk + "/movies")
        await parent.waitForContent()
        XCTAssertEqual(Set(parent.results.map(\.id)), [disk + "/movies/clip", disk + "/movies/new"])
        let initialBytes = try XCTUnwrap(parent.currentDirectoryTotals).allocatedSize
        try write("movies/while-open", bytes: 100_000)
        let live = await eventually(15) {
            parent.results.contains { $0.id == self.disk + "/movies/while-open" } &&
                (parent.currentDirectoryTotals?.allocatedSize ?? 0) > initialBytes &&
                (parent.directoryChanges[self.disk + "/movies/while-open"] ?? 0) > 0
        }
        XCTAssertTrue(live)
        XCTAssertEqual(catalog.selectedID, enclosing)
        XCTAssertEqual(owner.currentDirectoryPath, disk + "/albums")
        XCTAssertEqual(owner.viewPreferences, oldView)
        XCTAssertEqual(owner.sessionID, session)
        XCTAssertEqual(catalog.fileLocations.map(\.id), [volume, enclosing])
        catalog.select(volume)
        await owner.waitForContent()
        XCTAssertEqual(owner.currentDirectoryPath, disk + "/albums")
        XCTAssertEqual(owner.results.map(\.id), [disk + "/albums/photo"])
        catalog.select(enclosing)
        await parent.waitForContent()
        XCTAssertEqual(parent.currentDirectoryPath, disk + "/movies")
        let uuid = try XCTUnwrap(owner.volumeUUID)
        let folder = try XCTUnwrap(catalog.fileLocations.first { $0.id == enclosing })
        var options = LocationDiskOptions(folder)
        options.excluded.insert(uuid)
        let confirmation = try XCTUnwrap(catalog.diskExclusion(for: folder, options: options))
        XCTAssertEqual(confirmation.changes.map(\.monitoring), [.separate])
        XCTAssertEqual(parent.currentDirectoryPath, disk + "/movies")
        XCTAssertEqual(catalog.locationsCleared(byExcluding: [disk], of: folder).map(\.id), [enclosing])
        try catalog.excludeDisks(confirmation)
        await parent.waitForContent()
        XCTAssertEqual(parent.currentDirectoryPath, base.path)
        XCTAssertFalse(parent.canGoForward)
        XCTAssertNil(parent.mountedIndex(at: disk))
        XCTAssertNil(scope.mounts[disk]?.model)
        XCTAssertTrue(scope.mounts[disk]?.listingNote(in: .simplifiedChinese)?.contains("只记容量") == true)
        XCTAssertNil(scope.listing().rows.first { $0.id == disk }?.totals)
        XCTAssertEqual(owner.sessionID, session)
        XCTAssertEqual(owner.viewPreferences, oldView)
        XCTAssertEqual(catalog.selectedID, enclosing)
        try write("movies/still-watched", bytes: 300_000)
        let continued = await eventually(15) { change(owner) >= 550_000 }
        XCTAssertTrue(continued, "The separate disk location must keep the previous change and record the new one")
        try await close(catalog)
    }

    func testOnlyScannedDisksHaveData() async throws {
        try create("first")
        try attach("first", at: "mounts/disk")
        let disk = base.path + "/mounts/disk"
        try write("file", bytes: 1000, on: "mounts/disk")
        let present = OSAllocatedUnfairLock(initialState: true)
        let catalog = try included(present, at: disk)
        let around = try catalog.addLocation(path: base.path, diskOptions: .monitoring(try XCTUnwrap(RootIdentity.read(disk)?.volumeUUID?.uuidString))), first = try XCTUnwrap(catalog.includedLocations.first)
        XCTAssertFalse(try DatasetRegistry.load(from: DatasetRegistry.url(settings: settings)).datasets.contains { $0.volumeUUID != nil })
        // Not registered yet, it still gets no second dataset.
        let own = try catalog.addLocation(path: disk)
        XCTAssertEqual(catalog.fileLocations.first { $0.id == own }?.storageID, first.storageID)
        try catalog.removeLocation(own)

        // A disk that another location includes cannot lose its data here.
        let id = try catalog.addLocation(path: base.appendingPathComponent("mounts").path, diskOptions: .monitoring(first.volumeUUID!))
        let monitoring = await catalog.startFolderMonitoring()
        XCTAssertTrue(monitoring)
        try catalog.setIncludesDisk(false, volumeUUID: first.volumeUUID!, id: id)
        let row = try XCTUnwrap(catalog.includedDisks(of: try XCTUnwrap(catalog.fileLocations.first { $0.id == id })).first)
        XCTAssertEqual(row.state, .capacityOnly(.excluded))
        XCTAssertFalse(catalog.canRemoveData(of: row))
        try catalog.setIncludesDisk(false, volumeUUID: first.volumeUUID!, id: around)
        XCTAssertTrue(catalog.canRemoveData(of: row))
        try await close(catalog)
    }

    /// The disk is renamed while it is monitored below a location that skips a folder on it.
    func testIncludedDiskIsFollowedWithItsSkippedPaths() async throws {
        let present = OSAllocatedUnfairLock(initialState: true)
        let uuidBox = OSAllocatedUnfairLock<String?>(initialState: nil), mounts = [disk, elsewhere]
        try create("first")
        try attach("first")
        uuidBox.withLock { [disk] in $0 = RootIdentity.read(disk)?.volumeUUID?.uuidString }
        try write("file", bytes: 200_000)
        try write("skip/hidden", bytes: 100_000)
        let catalog = MonitoringCatalog(settingsURL: settings, migrateLegacyDefaults: false, diskAccessProbe: { .granted },
                                        recheckDelay: .milliseconds(5), mountedDisks: {
            let uuid = uuidBox.withLock { $0 }
            let path = mounts.first { RootIdentity.read($0)?.volumeUUID?.uuidString == uuid }
            return present.withLock { $0 } && path != nil ? [.startup, MountedDisk(path: path!, name: "FIRST", volumeUUID: uuid)] : [.startup]
        }, allowsDiskImages: true)
        let id = try catalog.addLocation(path: base.path, diskOptions: .monitoring(try XCTUnwrap(RootIdentity.read(disk)?.volumeUUID?.uuidString)))
        catalog.setExcludedPaths([disk + "/skip"], id: id)
        let monitoring = await catalog.startFolderMonitoring()
        XCTAssertTrue(monitoring)
        let first = try XCTUnwrap(catalog.includedLocations.first), model = try XCTUnwrap(catalog.model(for: first.id))
        let ready = await eventually(15) { model.canStopMonitoring && model.recordsCount >= 2 }
        XCTAssertTrue(ready)
        try write("change", bytes: 300_000)
        let changed = await eventually(15) { change(model) >= 300_000 }
        XCTAssertTrue(changed)

        try detach()
        catalog.refreshMountedDisks()
        try attach("first", at: "elsewhere")
        catalog.refreshMountedDisks()
        let followed = await eventually(20) {
            guard let model = catalog.model(for: first.id), catalog.includedLocations.first?.path == elsewhere else { return false }
            return model.canStopMonitoring && model.activity?.report(directory: elsewhere, interval: 3600).net ?? 0 >= 300_000
        }
        XCTAssertTrue(followed, catalog.model(for: first.id)?.statusText ?? "")
        XCTAssertEqual(catalog.includedLocations.first?.excludedPaths, [elsewhere + "/skip"])
        XCTAssertNil(catalog.model(for: first.id)?.controller?.withStore { $0.record(at: elsewhere + "/skip/hidden") })

        // A change after the move reaches the disk, and only its history starts again.
        try write("more/hidden", bytes: 100_000, on: "elsewhere")
        let folder = try XCTUnwrap(catalog.fileLocations.first), paths = catalog.skippedPaths(of: folder) + [elsewhere + "/more"]
        XCTAssertEqual(catalog.locationsCleared(byExcluding: paths, of: folder).map(\.id), [first.id])
        catalog.setExcludedPaths(paths, id: id)
        XCTAssertEqual(catalog.fileLocations.first?.excludedPaths, folder.excludedPaths)
        let applied = await eventually(15) {
            guard let model = catalog.model(for: first.id), model.canStopMonitoring else { return false }
            return model.controller?.withStore { $0.record(at: elsewhere + "/file") != nil && $0.record(at: elsewhere + "/more/hidden") == nil } == true
        }
        XCTAssertTrue(applied)
        XCTAssertEqual(catalog.includedLocations.first?.excludedPaths, [elsewhere + "/more", elsewhere + "/skip"])
        try await close(catalog)
    }

    // MARK: - Service

    func testUpgradeBorrowsExplicitDiskOnlyWhileEnabled() async throws {
        let uuid = "fixture"
        let first = mounted("/Volumes/Example", uuid)
        let rootID = UUID(), driveID = UUID()
        var root = location("/")
        root.id = rootID
        let drive = MonitorLocation(id: driveID, path: first.path, kind: .customDirectory, isEnabled: true,
                                    excludedPaths: [], volumeUUID: uuid, volumeRoot: "/")
        let scope = DiskInclusion(mounted: [.startup, first], datasets: [])
        for excluded in [false, true] {
            root.includesDisks = excluded ? false : nil
            XCTAssertEqual(scope.disks(of: root, sharing: [root, drive]).first?.exception == nil, !excluded)
        }
        root.includesDisks = nil
        root.excludedDisks = [uuid]
        XCTAssertEqual(scope.disks(of: root, sharing: [root, drive]).first?.exception, .excluded)
        root.excludedDisks = nil
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let stored = StoredMonitoringSettings(locations: [root, drive], selectedID: rootID, activeIDs: [],
                                               fileMonitoringRequested: false, showWindowAtLaunch: true,
                                               calibrationMinutes: 4320, historyRetentionDays: 7)
        try JSONEncoder().encode(stored).write(to: settings)
        let catalog = MonitoringCatalog(settingsURL: settings, migrateLegacyDefaults: false, diskAccessProbe: { .denied },
                                        mountedDisks: { [.startup, first] })
        XCTAssertEqual(catalog.wholeDiskLocation(volumeUUID: uuid)?.id, driveID)
        XCTAssertEqual(catalog.includedDisks(of: root).first?.state, .monitored)
        XCTAssertTrue(catalog.includedLocations.isEmpty)
        catalog.setLocationEnabled(false, id: driveID)
        XCTAssertNil(catalog.wholeDiskLocation(volumeUUID: uuid))
        XCTAssertEqual(catalog.includedDisks(of: root).first?.state, .capacityOnly(.off))
        catalog.setLocationEnabled(true, id: driveID)
        XCTAssertEqual(catalog.includedDisks(of: root).first?.state, .monitored)
        try catalog.removeLocation(driveID)
        XCTAssertTrue(catalog.includedLocations.isEmpty)
        XCTAssertNil(catalog.wholeDiskLocation(volumeUUID: uuid))
        try await close(catalog)
    }

    func testServiceSplitsLegacyWholeDiskShareBeforeWindowOpens() async throws {
        try create("first")
        try attach("first")
        try write("photos/one", bytes: 100_000)
        try write("photos/skip/private", bytes: 200_000)
        try write("outside", bytes: 300_000)
        let present = OSAllocatedUnfairLock(initialState: true)
        let old = try included(present, access: .denied)
        let parent = try old.addLocation(path: base.path)
        let volume = try XCTUnwrap(RootIdentity.read(disk)?.volumeUUID?.uuidString)
        let path = disk, childID = UUID(), oldID = DiskInclusion.includedID(volume)
        try await close(old)
        var config = try JSONDecoder().decode(StoredMonitoringSettings.self, from: Data(contentsOf: settings))
        config.locations.append(MonitorLocation(id: childID, path: disk + "/photos", kind: .customDirectory,
            isEnabled: true, excludedPaths: [disk + "/outside", disk + "/photos/skip"], volumeUUID: volume,
            datasetID: oldID, dataRoot: "/", volumeRoot: "/photos"))
        config.fileMonitoringRequested = true
        config.fullDiskAccessAcknowledged = true
        config.allowedDisks = [volume]
        try JSONEncoder().encode(config).write(to: settings)
        let whole = DatasetRegistry.Dataset(id: oldID, volumeUUID: volume, root: "/", mountPath: path,
            excludedPaths: [path + "/photos/skip"], locationIDs: [childID], folders: [childID.uuidString: "/photos"])
        let registry = DatasetRegistry.url(settings: settings)
        try JSONEncoder().encode(DatasetRegistry(datasets: [whole])).write(to: registry)
        let backup = MonitoringFiles(snapshot: state.appendingPathComponent("locations/\(oldID.uuidString).shidx"))
        try FileManager.default.createDirectory(at: backup.snapshot.deletingLastPathComponent(), withIntermediateDirectories: true)
        for file in [backup.snapshot, backup.history] { try Data("retained".utf8).write(to: file) }
        let host = DailyHost(settingsURL: settings, recheckDelay: .milliseconds(5),
            probe: { DiskAccessSettings.read(paths: ["/fixture.db"]) { _ in 0 } },
            mountedDisks: { [.startup, MountedDisk(path: path, name: "FIRST", volumeUUID: volume)] },
            allowsDiskImages: true)
        let ready = await eventually(15) {
            await host.tick()
            guard let page = try? await host.handle(.init(op: .page, id: childID)), !page.warming else { return false }
            return page.root == path + "/photos" && page.rows?.count == 1
        }
        XCTAssertTrue(ready)
        let implicit = try? await host.handle(.init(op: .page, id: oldID))
        XCTAssertNil(implicit)
        _ = try await host.handle(.init(op: .drain))
        let datasets = try DatasetRegistry.load(from: registry).datasets
        XCTAssertTrue(datasets.contains { $0.id == oldID && $0.root == "/" })
        let separate = try XCTUnwrap(datasets.first { $0.root == "/photos" })
        XCTAssertEqual(separate.excludedPaths, [path + "/photos/skip"])
        for _ in 0..<2 {
            let next = try included(present, access: .denied)
            let child = try XCTUnwrap(next.fileLocations.first { $0.id == childID })
            XCTAssertEqual(child.storageID, separate.id)
            XCTAssertTrue(child.ownsData)
            XCTAssertEqual(next.selectedID, parent)
            XCTAssertNil(next.wholeDiskLocation(volumeUUID: volume))
            next.showWindowAtLaunch.toggle()
            try await close(next)
            for file in [backup.snapshot, backup.history] { XCTAssertEqual(try Data(contentsOf: file), Data("retained".utf8)) }
        }
    }

    func testServiceIncludesDisksWithoutTheWindow() async throws {
        try create("first")
        try attach("first")
        try write("file", bytes: 200_000)
        try write("outside", bytes: 100_000, on: "folder")
        let present = OSAllocatedUnfairLock(initialState: true)
        let window = try included(present, access: .denied)
        let id = try window.addLocation(path: base.path, diskOptions: .monitoring(try XCTUnwrap(RootIdentity.read(disk)?.volumeUUID?.uuidString))), uuid = try XCTUnwrap(window.includedLocations.first?.volumeUUID)
        try await close(window)
        // A persisted opt-in also works before the window creates a registry.
        try FileManager.default.removeItem(at: DatasetRegistry.url(settings: settings))
        var stored = try JSONDecoder().decode(StoredMonitoringSettings.self, from: Data(contentsOf: settings))
        stored.fileMonitoringRequested = true
        stored.fullDiskAccessAcknowledged = true
        try JSONEncoder().encode(stored).write(to: settings)
        let written = try Data(contentsOf: settings), path = disk
        // The old service configuration has no grant. Even with file
        // access, the host must not sign up a disk until the user asks.
        let selection = try XCTUnwrap(stored.locations.firstIndex { $0.id == id })
        stored.locations[selection].monitoredDisks = nil
        try JSONEncoder().encode(stored).write(to: settings, options: .atomic)
        let host = DailyHost(settingsURL: settings, recheckDelay: .milliseconds(5),
                             probe: { DiskAccessSettings.read(paths: ["/fixture.db"]) { _ in 0 } }, mountedDisks: {
            present.withLock { $0 } ? [.startup, MountedDisk(path: path, name: "FIRST", volumeUUID: uuid)] : [.startup]
        }, allowsDiskImages: true)
        await host.tick()
        func dataset() throws -> DatasetRegistry.Dataset? {
            try DatasetRegistry.load(from: DatasetRegistry.url(settings: settings)).datasets.first { $0.volumeUUID == uuid }
        }
        _ = try await host.handle(.init(op: .synchronize))
        XCTAssertNil(try dataset())
        let notGranted = try? await host.handle(.init(op: .page, id: DiskInclusion.includedID(uuid)))
        XCTAssertNil(notGranted)
        try written.write(to: settings, options: .atomic)
        _ = try await host.handle(.init(op: .synchronize))
        let registered = try await eventually(15) { await host.tick(); return try dataset() != nil }
        XCTAssertTrue(registered)
        let other = try XCTUnwrap(dataset()?.locationIDs.first)
        func page(_ id: UUID) async -> DailyResponse? {
            await host.tick()
            return try? await host.handle(.init(op: .page, id: id, interval: 3600))
        }
        let ready = try await eventually(15) {
            guard let page = await page(other), !page.warming else { return false }
            return try page.rootTotals == scannedTotals()
        }
        XCTAssertTrue(ready)
        let outer = await eventually(15) { await page(id)?.warming == false }
        XCTAssertTrue(outer)

        try detach()
        present.withLock { $0 = false }
        await host.tick()
        let gone = await page(other)
        XCTAssertNil(gone, "The index of a disconnected disk is still open")
        let running = await page(id)
        XCTAssertEqual(running?.warming, false)
        XCTAssertNotNil(try dataset())

        try attach("first")
        try write("while-away", bytes: 300_000)
        present.withLock { $0 = true }
        let resumed = try await eventually(15) {
            guard let page = await page(other), !page.warming else { return false }
            return try page.rootTotals == scannedTotals() && page.history?.net ?? 0 >= 300_000
        }
        XCTAssertTrue(resumed)
        XCTAssertEqual(try Data(contentsOf: settings), written)
        _ = try await host.handle(.init(op: .drain))
    }
}
