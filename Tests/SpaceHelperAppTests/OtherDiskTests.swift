import Darwin
import XCTest
@testable import SpaceHelperApp
@testable import SpaceHelperCore
@testable import SpaceHelperEngine
import SpaceHelperProtocol

/// Locations on a disk that can be disconnected.
@MainActor
final class OtherDiskTests: DiskImageTestCase {
    private func assertRefused(_ catalog: MonitoringCatalog, _ path: String, _ message: String, line: UInt = #line) {
        XCTAssertThrowsError(try catalog.addLocation(path: path), line: line) {
            XCTAssertEqual(($0 as? MonitorLocationError)?.errorDescription, message, line: line)
        }
    }

    func testOnlyIdentifiableLocalDisksAreAccepted() throws {
        try create("first")
        try attach("first")
        try write("folder/file", bytes: 1000)
        let strict = catalog(images: false), open = catalog()
        defer { strict.prepareForTermination(); open.prepareForTermination() }
        assertRefused(strict, disk, "不支持磁盘映像")
        assertRefused(strict, "/dev", "不支持系统隐藏的卷")
        assertRefused(strict, base.path + "/nothing", "请选择存在的目录")
        XCTAssertTrue(strict.fileLocations.isEmpty)

        let whole = try open.addLocation(path: disk), folder = try open.addLocation(path: disk + "/folder")
        XCTAssertEqual(try open.addLocation(path: disk), whole)
        let uuid = try XCTUnwrap(RootIdentity.read(disk)?.volumeUUID?.uuidString)
        let stored = try DatasetRegistry.load(from: DatasetRegistry.url(settings: settings)).datasets
        // Two locations, but only the whole disk owns an index. The folder keeps its own navigation root.
        XCTAssertNotEqual(folder, whole)
        XCTAssertEqual(open.fileLocations.map(\.id), [whole, folder])
        XCTAssertEqual(open.fileLocations.map(\.volumeUUID), [uuid, uuid])
        XCTAssertEqual(open.fileLocations.map(\.volumeRoot), ["/", "/folder"])
        XCTAssertEqual(open.fileLocations.map(\.path), [disk, disk + "/folder"])
        XCTAssertEqual(open.fileLocations.map(\.storageID), [whole, whole])
        XCTAssertEqual(open.fileLocations.map(\.dataPath), [disk, disk])
        XCTAssertEqual(stored.map(\.id), [whole])
        let dataset = try XCTUnwrap(stored.first)
        XCTAssertEqual(dataset.volumeUUID, uuid)
        XCTAssertEqual(dataset.root, "/")
        XCTAssertEqual(dataset.path, disk)
        XCTAssertEqual(dataset.locationIDs, [whole, folder])
        XCTAssertEqual(dataset.folders, [folder.uuidString: "/folder"])
        XCTAssertEqual(open.fileLocations.map { $0.availability(allowsDiskImages: true) }, [.connected, .connected])
        XCTAssertEqual(open.fileLocations.map(\.kind), [.customDirectory, .customDirectory])

        try FileManager.default.removeItem(atPath: disk + "/folder")
        XCTAssertEqual(open.fileLocations.map { $0.availability(allowsDiskImages: true) }, [.connected, .missing])
        try detach()
        XCTAssertEqual(open.fileLocations.map { $0.availability(allowsDiskImages: true) }, [.disconnected, .disconnected])
        for language in InterfaceLanguage.allCases {
            for state in [LocationAvailability.disconnected, .missing] {
                let text = language.text(state.stopMessage(at: "12:00")), short = language.text(try XCTUnwrap(state.statusMessage))
                XCTAssertTrue(text.hasPrefix(short) && text.hasSuffix("12:00"), text)
                XCTAssertEqual(text.contains("未连接") || text.contains("位置不存在"), language == .simplifiedChinese)
            }
        }
    }

    func testAnotherDiskAtThePathIsNotRead() async throws {
        try create("first")
        try create("second")
        try attach("second")
        try write("stranger", bytes: 5000)
        try detach()
        try attach("first")
        try write("file", bytes: 200_000)
        let catalog = catalog()
        let id = try catalog.addLocation(path: disk)
        let monitoring = await catalog.startFolderMonitoring()
        XCTAssertTrue(monitoring)
        let model = try XCTUnwrap(catalog.model(for: id))
        let ready = await eventually { model.canStopMonitoring && model.recordsCount >= 2 }
        XCTAssertTrue(ready, "\(model.statusText) \(model.recordsCount)")
        try detach()
        try attach("second")
        catalog.refreshMountedDisks()
        let closed = await eventually { model.canStartMonitoring }
        XCTAssertTrue(closed)
        let records = model.recordsCount
        XCTAssertEqual(model.statusText, "未连接")
        XCTAssertNil(model.errorMessage)
        XCTAssertNotNil(model.stoppedAt)
        let files = try Self.contents(of: base.appendingPathComponent("access-probe/locations"))
        try await Task.sleep(for: .seconds(4))
        XCTAssertTrue(model.canStartMonitoring)
        XCTAssertEqual(try Self.contents(of: base.appendingPathComponent("access-probe/locations")), files)
        try await close(catalog)

        // A later launch shows the saved results without the disk.
        let next = self.catalog()
        next.restoreMonitoring()
        next.setWindowSection(.monitoring)
        let restored = try XCTUnwrap(next.model(for: id))
        let shown = await eventually { restored.recordsCount == records }
        XCTAssertTrue(shown, restored.statusText)
        let listed = await eventually { restored.results.contains { $0.id == disk + "/file" } }
        XCTAssertTrue(listed)
        XCTAssertFalse(restored.results.contains { $0.id == disk + "/stranger" })
        XCTAssertEqual(restored.statusText, "未连接")
        XCTAssertFalse(restored.isMonitoring)
        XCTAssertEqual(try Self.contents(of: base.appendingPathComponent("access-probe/locations")), files)
        try await close(next)
    }

    private static func contents(of folder: URL) throws -> [String: Data] {
        let names = try FileManager.default.subpathsOfDirectory(atPath: folder.path).filter { !$0.contains("Delivery") }
        return names.reduce(into: [:]) { $0[$1] = try? Data(contentsOf: folder.appendingPathComponent($1)) }
    }

    func testAPFSDiskContinuesAfterReconnecting() async throws { try await checkReconnect("APFS") }
    func testExFATDiskContinuesAfterReconnecting() async throws { try await checkReconnect("ExFAT") }

    private func checkReconnect(_ fileSystem: String) async throws {
        try create("first", fileSystem)
        try create("second")
        try attach("first")
        try write("folder/file", bytes: 200_000)
        let catalog = catalog()
        let id = try catalog.addLocation(path: disk)
        let monitoring = await catalog.startFolderMonitoring()
        XCTAssertTrue(monitoring)
        let model = try XCTUnwrap(catalog.model(for: id))
        model.changeInterval = .hour
        let ready = await eventually { model.canStopMonitoring && model.recordsCount >= 3 }
        XCTAssertTrue(ready, model.statusText)
        try write("seen", bytes: 400_000)
        let seen = await eventually { model.intervalChangeBytes >= 400_000 }
        XCTAssertTrue(seen, "\(model.intervalChangeBytes)")
        let change = model.intervalChangeBytes, device = RootIdentity.read(disk)?.directory.deviceID

        try detach()
        catalog.refreshMountedDisks()
        let closed = await eventually { model.canStartMonitoring }
        XCTAssertTrue(closed)
        XCTAssertEqual(model.statusText, "未连接")
        let kept = await eventually { model.intervalChangeBytes == change && model.recordsCount >= 4 }
        XCTAssertTrue(kept, "\(model.intervalChangeBytes) \(model.recordsCount)")

        try attachUnderAnotherDeviceNumber(than: device)
        try write("while-away", bytes: 300_000)
        catalog.refreshMountedDisks()
        let resumed = try await eventually { try model.canStopMonitoring && model.totals == self.scannedTotals() }
        XCTAssertTrue(resumed, "\(model.statusText) \(model.totals)")
        let continued = await eventually { model.intervalChangeBytes >= change + 300_000 }
        XCTAssertTrue(continued, "\(model.intervalChangeBytes) after \(change)")
        XCTAssertTrue(model.activityGap)
        XCTAssertNil(model.stoppedAt)
        try await close(catalog)
    }

    func testServiceClosesAndReopensTheIndex() async throws {
        try create("first")
        try create("second")
        try attach("first")
        try write("file", bytes: 200_000)
        let window = catalog()
        let id = try window.addLocation(path: disk)
        window.setFullDiskAccessAcknowledged(true)
        try await close(window)
        var stored = try JSONDecoder().decode(StoredMonitoringSettings.self, from: Data(contentsOf: settings))
        stored.fileMonitoringRequested = true
        stored.fullDiskAccessAcknowledged = true
        try JSONEncoder().encode(stored).write(to: settings)

        let host = DailyHost(settingsURL: settings, recheckDelay: .milliseconds(5),
                             probe: { DiskAccessSettings.read(paths: ["/fixture.db"]) { _ in 0 } }, allowsDiskImages: true)
        func page() async throws -> DailyResponse {
            await host.tick()
            return try await host.handle(.init(op: .page, id: id, interval: 3600))
        }
        let ready = try await eventually { let page = try await page(); return !page.warming && page.records >= 2 }
        XCTAssertTrue(ready)
        let device = RootIdentity.read(disk)?.directory.deviceID
        try detach()
        await host.tick()
        do {
            _ = try await page()
            XCTFail("The index of a disconnected disk is still open")
        } catch {}
        let files = MonitoringFilesOnDisk(settings: settings, id: id)
        let saved = try files.records(root: disk)
        XCTAssertGreaterThanOrEqual(saved, 2)

        try attachUnderAnotherDeviceNumber(than: device)
        try write("while-away", bytes: 300_000)
        let resumed = try await eventually {
            let page = try await page()
            return try !page.warming && page.rootTotals == self.scannedTotals() && page.history?.net ?? 0 >= 300_000
        }
        XCTAssertTrue(resumed)

        // This time the service does not look while the disk is away.
        let latest = RootIdentity.read(disk)?.directory.deviceID
        try detach("copy")
        try detach()
        try attachUnderAnotherDeviceNumber(than: latest)
        try write("later", bytes: 100_000)
        let continued = try await eventually {
            guard let page = try? await page() else { return false }
            return try !page.warming && page.rootTotals == self.scannedTotals()
        }
        XCTAssertTrue(continued)
        _ = try await host.handle(.init(op: .drain))
    }

    private struct MonitoringFilesOnDisk {
        let settings: URL
        let id: UUID
        func records(root: String) throws -> Int {
            let file = settings.deletingLastPathComponent().appendingPathComponent("locations/\(id.uuidString).shidx")
            return try SnapshotStore().load(from: file, expectedRoot: root).store.recordCount
        }
    }

    /// A start gives way to an eject. The disk stays when another program uses it.
    func testStartIsRepeatedWhenTheDiskStays() async throws {
        try create("first")
        try attach("first")
        for index in 0..<40_000 { FileManager.default.createFile(atPath: disk + "/\(index)", contents: nil) }
        let catalog = catalog()
        let id = try catalog.addLocation(path: disk)
        let monitoring = await catalog.startFolderMonitoring()
        XCTAssertTrue(monitoring)
        let model = try XCTUnwrap(catalog.model(for: id))
        while model.controller == nil { await Task.yield() }
        let controller = try XCTUnwrap(model.controller)
        while model.isStarting, !controller.currentStatus().isRebuilding { await Task.yield() }
        controller.prepareForUnmount()
        let requested = Date()
        let interrupted = await eventually { model.canStartMonitoring }
        XCTAssertTrue(interrupted)
        XCTAssertNotNil(model.retryTime, "The scan ended before the request")
        XCTAssertNil(model.errorMessage)
        let resumed = await eventually { model.canStopMonitoring && model.recordsCount > 40_000 }
        XCTAssertTrue(resumed, model.statusText)
        XCTAssertGreaterThan(Date().timeIntervalSince(requested), IndexController.unmountWait - 0.5)
        try await close(catalog)
    }

    func testDatasetIsNotOpenedForAnotherDisk() async throws {
        try create("first")
        try create("second")
        try attach("first")
        try write("file", bytes: 200_000)
        let uuid = try XCTUnwrap(RootIdentity.read(disk)?.volumeUUID?.uuidString)
        let state = base.appendingPathComponent("state")
        let files = MonitoringFiles(snapshot: state.appendingPathComponent("one.shidx"))
        func open() throws -> MonitoringSession {
            try DatasetOwner.shared.open(root: disk, volumeUUID: uuid, files: files, activity: SpaceActivity(root: disk),
                                         writer: .init(), exclusions: [], scopeExclusions: [])
        }
        let session = try open()
        try session.start()
        try session.controller.saveSnapshot(to: files.snapshot)
        try session.close()
        let device = RootIdentity.read(disk)?.directory.deviceID
        let saved = try Self.contents(of: state)
        try detach()
        XCTAssertThrowsError(try open()) { XCTAssertTrue($0 is DatasetOwner.NotConnected) }
        try attach("second")
        XCTAssertThrowsError(try open()) { XCTAssertTrue($0 is DatasetOwner.NotConnected) }
        XCTAssertEqual(try Self.contents(of: state), saved)
        // The controller refuses the disk by itself as well.
        let controller = IndexController(rootPath: disk)
        controller.requiredVolume = UUID(uuidString: uuid)
        XCTAssertThrowsError(try controller.start())
        controller.stop()

        try detach()
        try attachUnderAnotherDeviceNumber(than: device)
        let current = try XCTUnwrap(RootIdentity.read(disk)).directory.deviceID
        let reopened = try open()
        let devices = reopened.controller.withStore { Set($0.records.values.map(\.identity.deviceID)) }
        XCTAssertEqual(devices, [current])
        try reopened.close()
    }

    /// A disk that comes back before anyone noticed its loss.
    func testQuickReconnectUnderAnotherDeviceNumberContinues() async throws {
        try create("first")
        try create("second")
        try attach("first")
        try write("file", bytes: 200_000)
        let catalog = catalog()
        let id = try catalog.addLocation(path: disk)
        let monitoring = await catalog.startFolderMonitoring()
        XCTAssertTrue(monitoring)
        let model = try XCTUnwrap(catalog.model(for: id))
        let ready = await eventually { model.canStopMonitoring && model.recordsCount >= 2 }
        XCTAssertTrue(ready, model.statusText)
        let device = RootIdentity.read(disk)?.directory.deviceID
        try detach()
        try attachUnderAnotherDeviceNumber(than: device)
        try write("while-away", bytes: 300_000)
        let resumed = try await eventually { try model.canStopMonitoring && model.totals == self.scannedTotals() && model.recordsCount >= 3 }
        XCTAssertTrue(resumed, "\(model.statusText) \(model.recordsCount)")
        try await close(catalog)
    }

    func testCopyOfADiskIsNotMistakenForIt() async throws {
        try create("first", "ExFAT")
        try FileManager.default.copyItem(at: base.appendingPathComponent("first.dmg"), to: base.appendingPathComponent("copy.dmg"))
        try attach("first")
        let catalog = catalog()
        defer { catalog.prepareForTermination() }
        let id = try catalog.addLocation(path: disk)
        try attach("copy", at: "copy")
        XCTAssertEqual(RootIdentity.read(base.path + "/copy")?.volumeUUID, RootIdentity.read(disk)?.volumeUUID)
        assertRefused(catalog, base.path + "/copy", "另一块已连接的磁盘有相同的卷标识。请先断开其中一块")
        let location = try XCTUnwrap(catalog.fileLocations.first { $0.id == id })
        XCTAssertEqual(location.availability(allowsDiskImages: true), .connected)
        try detach()
        XCTAssertEqual(location.availability(allowsDiskImages: true), .disconnected)
    }

    func testCapacityRefreshMatchesTheMountedDiskAndRejectsStaleIdentity() throws {
        for (name, format) in [("first", "APFS"), ("second", "ExFAT")] {
            try create(name, format)
            try attach(name)
            try write("sample", bytes: 1_048_576)
            var mounted = try XCTUnwrap(PassiveMounts.snapshot(only: disk)?.first)
            let reading = try XCTUnwrap(VolumeCapacitySample.refresh(mounted)?.sample)
            var info = statfs()
            XCTAssertEqual(statfs(disk, &info), 0)
            XCTAssertEqual(reading.capacity, Int64(info.f_blocks * UInt64(info.f_bsize)))
            let available = Int64(info.f_bavail * UInt64(info.f_bsize))
            XCTAssertEqual(reading.available, available, accuracy: 16 * 1024)
            if format == "APFS" { XCTAssertNotNil(reading.used[disk]) }
            else { XCTAssertTrue(reading.used.isEmpty) }
            let key = try XCTUnwrap(mounted.attachment)
            mounted.attachment = .init(path: disk, source: key.source, fsid: key.fsid ^ 1, media: key.media)
            XCTAssertNil(VolumeCapacitySample.refresh(mounted))
            let wrong = MountedDisk(path: disk, name: nil, volumeUUID: UUID().uuidString, attachment: key)
            XCTAssertNil(VolumeCapacitySample.refresh(wrong))
            try detach()
        }
    }

    func testFolderShowsTheCapacityOfItsOwnDisk() async throws {
        try create("first")
        try attach("first")
        let uuid = try XCTUnwrap(RootIdentity.read(disk)?.volumeUUID?.uuidString)
        var mounted = [MountedDisk.startup, MountedDisk(path: disk, name: "FIRST", volumeUUID: uuid)]
        let catalog = MonitoringCatalog(settingsURL: settings, migrateLegacyDefaults: false, diskAccessProbe: { .denied },
                                        recheckDelay: .milliseconds(5), mountedDisks: { mounted }, allowsDiskImages: true)
        defer { catalog.prepareForTermination() }
        let id = try catalog.addLocation(path: disk)
        XCTAssertEqual(catalog.selectedID, id)
        let history = catalog.selectedVolumeHistory
        XCTAssertFalse(history === catalog.volumeHistory)
        let sampled = await eventually { history.reports[.hour]?.latest.capacity != nil }
        XCTAssertTrue(sampled)
        let capacity = try XCTUnwrap(history.reports[.hour]?.latest.capacity)
        XCTAssertLessThan(capacity, 40_000_000)
        let model = try XCTUnwrap(catalog.model(for: id))
        model.updateVolumeCapacity()
        XCTAssertEqual(model.totalCapacity, capacity)
        XCTAssertTrue(model.capacityHistory === history)

        try detach()
        mounted.removeLast()
        model.updateVolumeCapacity()
        XCTAssertEqual(model.totalCapacity, capacity, "The empty mount point showed the startup disk")
        catalog.refreshMountedDisks()
        XCTAssertEqual(catalog.selectedVolumeHistory.reports[.hour]?.latest.capacity, capacity)
        XCTAssertEqual(catalog.selectedID, id)
    }

    func testMissingFolderKeepsItsResults() async throws {
        let folder = base.appendingPathComponent("plain"), away = base.appendingPathComponent("away")
        try write("file", bytes: 200_000, on: "plain")
        let catalog = catalog()
        let id = try catalog.addLocation(path: folder.path)
        let monitoring = await catalog.startFolderMonitoring()
        XCTAssertTrue(monitoring)
        let model = try XCTUnwrap(catalog.model(for: id))
        let ready = await eventually { model.canStopMonitoring && model.recordsCount == 2 }
        XCTAssertTrue(ready, model.statusText)
        try FileManager.default.moveItem(at: folder, to: away)
        let closed = await eventually { model.canStartMonitoring }
        XCTAssertTrue(closed, model.statusText)
        XCTAssertEqual(model.statusText, "位置不存在")
        XCTAssertEqual(model.recordsCount, 2)
        XCTAssertNil(model.errorMessage)
        try FileManager.default.moveItem(at: away, to: folder)
        let resumed = await eventually { model.canStopMonitoring && model.recordsCount == 2 }
        XCTAssertTrue(resumed, model.statusText)
        try await close(catalog)
    }

    func testAPFSDiskIsFollowedToAnotherPath() async throws { try await checkMove("APFS") }
    func testExFATDiskIsFollowedToAnotherPath() async throws { try await checkMove("ExFAT") }

    private func checkMove(_ fileSystem: String) async throws {
        try create("first", fileSystem)
        try attach("first")
        try write("work/sub/file", bytes: 200_000)
        try write("work/skipped/file", bytes: 200_000)
        let catalog = catalog()
        let id = try catalog.addLocation(path: disk + "/work")
        catalog.setExcludedPaths([disk + "/work/skipped"], id: id)
        let monitoring = await catalog.startFolderMonitoring()
        XCTAssertTrue(monitoring)
        let model = try XCTUnwrap(catalog.model(for: id))
        model.changeInterval = .hour
        let ready = await eventually { model.canStopMonitoring && model.recordsCount >= 3 }
        XCTAssertTrue(ready, model.statusText)
        try write("work/sub/seen", bytes: 400_000)
        let seen = await eventually { model.intervalChangeBytes >= 400_000 }
        XCTAssertTrue(seen, "\(model.intervalChangeBytes)")
        // ExFAT stores extended attributes in files of their own.
        let change = model.intervalChangeBytes, records = model.recordsCount
        model.openDirectory(disk + "/work/sub")

        try detach()
        try attach("first", at: "elsewhere")
        try write("work/sub/while-away", bytes: 300_000, on: "elsewhere")
        catalog.refreshMountedDisks()
        let moved = await eventually { catalog.model(for: id) !== model }
        XCTAssertTrue(moved)
        let location = try XCTUnwrap(catalog.fileLocations.first)
        XCTAssertEqual(location.path, elsewhere + "/work")
        XCTAssertEqual(location.excludedPaths, [elsewhere + "/work/skipped"])
        XCTAssertEqual(location.storageID, id)
        let current = try XCTUnwrap(catalog.model(for: id))
        let resumed = await eventually { current.canStopMonitoring && current.recordsCount > records }
        XCTAssertTrue(resumed, "\(current.statusText) \(current.recordsCount)")
        let continued = await eventually { current.intervalChangeBytes >= change + 300_000 }
        XCTAssertTrue(continued, "\(current.intervalChangeBytes) after \(change)")
        XCTAssertEqual(current.currentDirectoryPath, elsewhere + "/work/sub")
        XCTAssertEqual(try catalog.addLocation(path: elsewhere + "/work"), id)
        let stored = try DatasetRegistry.load(from: DatasetRegistry.url(settings: settings)).datasets
        XCTAssertEqual(stored.map(\.path), [elsewhere + "/work"])
        let later = current.recordsCount
        try await close(catalog)

        // A location that is not monitored shows its results under the new path as well.
        try detach("elsewhere")
        try attach("first")
        let files = try Self.contents(of: base.appendingPathComponent("access-probe/locations"))
        let next = MonitoringCatalog(settingsURL: settings, migrateLegacyDefaults: false, diskAccessProbe: { .denied },
                                     recheckDelay: .milliseconds(5), mountedDisks: { [.startup] }, allowsDiskImages: true)
        next.restoreMonitoring()
        next.setWindowSection(.monitoring)
        let shown = await eventually {
            next.fileLocations.first?.path == self.disk + "/work" && next.model(for: id)?.recordsCount == later
        }
        XCTAssertTrue(shown, next.model(for: id)?.statusText ?? "")
        let reader = try XCTUnwrap(next.model(for: id))
        let kept = await eventually { reader.intervalChangeBytes >= change + 300_000 }
        XCTAssertTrue(kept, "\(reader.intervalChangeBytes)")
        XCTAssertEqual(try Self.contents(of: base.appendingPathComponent("access-probe/locations")), files)
        try await close(next)
    }

    func testServiceFollowsTheDiskWithoutTheWindow() async throws {
        try create("first")
        try attach("first")
        try write("file", bytes: 200_000)
        let window = catalog()
        let id = try window.addLocation(path: disk)
        try await close(window)
        var stored = try JSONDecoder().decode(StoredMonitoringSettings.self, from: Data(contentsOf: settings))
        stored.fileMonitoringRequested = true
        stored.fullDiskAccessAcknowledged = true
        try JSONEncoder().encode(stored).write(to: settings)
        let written = try Data(contentsOf: settings)
        let host = DailyHost(settingsURL: settings, recheckDelay: .milliseconds(5),
                             probe: { DiskAccessSettings.read(paths: ["/fixture.db"]) { _ in 0 } }, allowsDiskImages: true)
        func page() async -> DailyResponse? {
            await host.tick()
            return try? await host.handle(.init(op: .page, id: id, interval: 3600))
        }
        let ready = await eventually { let page = await page(); return page?.warming == false && page?.records ?? 0 >= 2 }
        XCTAssertTrue(ready)
        try detach()
        try attach("first", at: "elsewhere")
        try write("while-away", bytes: 300_000, on: "elsewhere")
        let resumed = try await eventually {
            guard let page = await page(), !page.warming, page.root == self.elsewhere else { return false }
            return try page.rootTotals == self.totals(at: self.elsewhere) && page.history?.net ?? 0 >= 300_000
        }
        XCTAssertTrue(resumed)
        XCTAssertEqual(try Data(contentsOf: settings), written)
        _ = try await host.handle(.init(op: .drain))
    }

    func testCopiesAtOtherPathsAreNotFollowed() throws {
        try create("first", "ExFAT")
        try FileManager.default.copyItem(at: base.appendingPathComponent("first.dmg"), to: base.appendingPathComponent("copy.dmg"))
        try attach("first")
        let catalog = catalog()
        defer { catalog.prepareForTermination() }
        let id = try catalog.addLocation(path: disk)
        let location = try XCTUnwrap(catalog.fileLocations.first { $0.id == id })
        try detach()
        try attach("first", at: "elsewhere")
        XCTAssertEqual(location.state(allowsDiskImages: true).mountPath, elsewhere)
        try attach("copy", at: "copy")
        XCTAssertNil(location.state(allowsDiskImages: true).mountPath)
        XCTAssertEqual(location.state(allowsDiskImages: true).availability, .disconnected)
    }

    /// The service followed the disk. The settings still name the old path, where a copy is now.
    func testCopyAtTheOldPathIsNotReadAfterARestart() async throws {
        try create("first", "ExFAT")
        try attach("first")
        try write("file", bytes: 200_000)
        let window = catalog()
        let id = try window.addLocation(path: disk)
        try await close(window)
        var stored = try JSONDecoder().decode(StoredMonitoringSettings.self, from: Data(contentsOf: settings))
        stored.fileMonitoringRequested = true
        stored.fullDiskAccessAcknowledged = true
        try JSONEncoder().encode(stored).write(to: settings)
        func host() -> DailyHost {
            DailyHost(settingsURL: settings, recheckDelay: .milliseconds(5),
                      probe: { DiskAccessSettings.read(paths: ["/fixture.db"]) { _ in 0 } }, allowsDiskImages: true)
        }
        func isReady(_ host: DailyHost) async -> Bool {
            await eventually(15) {
                await host.tick()
                guard let page = try? await host.handle(.init(op: .page, id: id, interval: 3600)) else { return false }
                return !page.warming && page.root == elsewhere && page.records >= 2
            }
        }
        try detach()
        try FileManager.default.copyItem(at: base.appendingPathComponent("first.dmg"), to: base.appendingPathComponent("copy.dmg"))
        try attach("first", at: "elsewhere")
        let first = host()
        let followed = await isReady(first)
        XCTAssertTrue(followed)
        _ = try await first.handle(.init(op: .drain))

        try attach("copy", at: "disk")
        try write("only-on-the-copy", bytes: 400_000)
        let second = host()
        let kept = await isReady(second)
        XCTAssertTrue(kept)
        let page = try await second.handle(.init(op: .page, id: id, interval: 3600))
        XCTAssertEqual(page.rootTotals, try totals(at: elsewhere))
        XCTAssertEqual(page.history?.net ?? 0, 0)
        _ = try await second.handle(.init(op: .drain))
        XCTAssertEqual(try DatasetRegistry.load(from: DatasetRegistry.url(settings: settings)).datasets.map(\.mountPath), [elsewhere])
        let next = catalog()
        XCTAssertEqual(next.fileLocations.map(\.path), [elsewhere])
        try await close(next)
    }

    /// An older version saved the settings while the disk was at another path.
    func testFolderOnAMovedDiskIsFoundAgainAfterADowngrade() throws {
        let id = UUID(), dataset = UUID()
        let registry = DatasetRegistry(datasets: [.init(id: dataset, volumeUUID: "a", root: "/work", mountPath: "/Volumes/B",
                                                        excludedPaths: [], locationIDs: [id])])
        let old = MonitorLocation(id: id, path: "/Volumes/A/work", kind: .customDirectory, isEnabled: true,
                                  excludedPaths: ["/Volumes/A/work/x"], volumeUUID: "a")
        let found = try XCTUnwrap(registry.resolving([old]).first)
        XCTAssertEqual(found.datasetID, dataset)
        XCTAssertEqual(found.path, "/Volumes/B/work")
        XCTAssertEqual(found.excludedPaths, ["/Volumes/B/work/x"])
        XCTAssertEqual(registry.resolving([found]), [found])
    }

    /// Nothing is known about the folder on the disk while the registry is unreadable.
    func testLocationWithoutItsFolderOnTheDiskIsNotMoved() throws {
        try create("first")
        try attach("first")
        try write("work/file", bytes: 1000)
        let uuid = try XCTUnwrap(RootIdentity.read(disk)?.volumeUUID?.uuidString)
        let location = MonitorLocation(id: UUID(), path: disk + "/work", kind: .customDirectory, isEnabled: true, excludedPaths: [], volumeUUID: uuid)
        XCTAssertEqual(location.state(allowsDiskImages: true).availability, .connected)
        XCTAssertNil(location.state(allowsDiskImages: true).mountPath)
        try detach()
        try attach("first", at: "elsewhere")
        XCTAssertEqual(location.state(allowsDiskImages: true).availability, .disconnected)
        XCTAssertNil(location.state(allowsDiskImages: true).mountPath)
    }

    func testImageOfADiskIsNotFollowed() throws {
        try create("first")
        try attach("first")
        let uuid = try XCTUnwrap(RootIdentity.read(disk)?.volumeUUID?.uuidString)
        let location = MonitorLocation(id: UUID(), path: "/Volumes/gone", kind: .customDirectory, isEnabled: true, excludedPaths: [],
                                       volumeUUID: uuid, volumeRoot: "/")
        XCTAssertEqual(location.state(allowsDiskImages: true).mountPath, disk)
        XCTAssertNil(location.state(allowsDiskImages: false).mountPath)
        var there = location
        there.path = disk
        XCTAssertEqual(there.state(allowsDiskImages: true).availability, .connected)
        XCTAssertEqual(there.state(allowsDiskImages: false).availability, .disconnected)
    }

    /// The index and its history are replaced one after the other.
    func testInterruptedMoveIsContinued() throws {
        try create("first")
        try attach("first")
        try write("file", bytes: 200_000)
        let uuid = try XCTUnwrap(RootIdentity.read(disk)?.volumeUUID?.uuidString)
        let state = base.appendingPathComponent("state")
        let files = MonitoringFiles(snapshot: state.appendingPathComponent("one.shidx"))
        func open(_ root: String) throws -> MonitoringSession {
            try DatasetOwner.shared.open(root: root, volumeUUID: uuid, files: files, activity: SpaceActivity(root: root),
                                         writer: .init(), exclusions: [], scopeExclusions: [])
        }
        let session = try open(disk)
        try session.start()
        session.activity.record([disk + "/file": 4096], source: .live)
        try session.controller.saveSnapshot(to: files.snapshot)
        try session.close()
        let saved = try Self.contents(of: state)
        try detach()
        try attach("first", at: "elsewhere")

        chmod(state.path, 0o500)
        XCTAssertThrowsError(try open(elsewhere)) {
            XCTAssertTrue($0 is DatasetOwner.NotRelocated, "\($0)")
            XCTAssertNotNil(DatasetOwner.retryDelay(after: $0))
        }
        chmod(state.path, 0o700)
        XCTAssertEqual(try Self.contents(of: state), saved)

        // Closed before anything was saved: only the index has the new path.
        try open(elsewhere).close()
        XCTAssertNotEqual(try Data(contentsOf: files.snapshot), saved["one.shidx"])
        XCTAssertEqual(try Data(contentsOf: files.history), saved[files.history.lastPathComponent])
        let resumed = try open(elsewhere)
        XCTAssertNotNil(resumed.restoration)
        XCTAssertNotEqual(resumed.restoration, .incompatible)
        XCTAssertEqual(resumed.activity.report(directory: elsewhere, interval: 3600).net, 4096)
        try resumed.start()
        try resumed.close()
        XCTAssertEqual(ChangeHistoryStore.load(from: files.history)?.activity?.root, elsewhere)
    }
}
