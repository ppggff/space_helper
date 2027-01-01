import XCTest
@testable import SpaceHelperApp
@testable import SpaceHelperCore
@testable import SpaceHelperEngine

@MainActor
final class DatasetTests: XCTestCase {
    private var base: URL!
    private var settings: URL { base.appendingPathComponent("state/settings.json") }
    private var registry: URL { DatasetRegistry.url(settings: settings) }

    override func setUp() async throws {
        base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("datasets-\(UUID())")
        for name in ["state", "project/inner", "notes"] { try folder(name) }
    }

    // Diagnostics can still be written in the background.
    override func tearDown() async throws { try? FileManager.default.removeItem(at: base) }

    private func folder(_ name: String) throws {
        try FileManager.default.createDirectory(at: base.appendingPathComponent(name), withIntermediateDirectories: true)
    }

    private func path(_ name: String) -> String { base.appendingPathComponent(name).path }

    private func catalog() -> MonitoringCatalog {
        MonitoringCatalog(settingsURL: settings, migrateLegacyDefaults: false, diskAccessProbe: { .granted },
                          recheckDelay: .milliseconds(5), mountedDisks: { [.startup] })
    }

    /// Changes the saved settings the way another version of the app would.
    private func editLocations(_ change: (inout [String: Any]) -> Void) throws {
        var stored = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any])
        var locations = try XCTUnwrap(stored["locations"] as? [[String: Any]])
        for index in locations.indices { change(&locations[index]) }
        stored["locations"] = locations
        try JSONSerialization.data(withJSONObject: stored).write(to: settings)
    }

    /// The keys that the version before datasets existed knows.
    private static let oldKeys: Set = ["id", "path", "kind", "isEnabled", "excludedPaths", "name", "groupedPaths", "volumeUUID", "monitorsFiles"]

    private func model(_ files: MonitoringFiles, root: String) -> IndexViewModel {
        let model = IndexViewModel(snapshotURL: files.snapshot, calibrationInterval: .infinity)
        model.rootPath = root
        return model
    }

    func testOldSettingsKeepTheirFiles() throws {
        let ids = [UUID(), UUID(), UUID(), UUID()]
        let names = ["project", "project/inner", "notes"]
        var locations: [[String: Any]] = zip(ids, names).map {
            ["id": $0.uuidString, "path": path($1), "kind": "customDirectory", "isEnabled": $1 != "notes", "excludedPaths": [path($1) + "/skip"]]
        }
        locations.append(["id": ids[3].uuidString, "path": "/Volumes/Backup", "kind": "disk", "isEnabled": true,
                          "excludedPaths": [String](), "volumeUUID": "A-DISK"])
        try JSONSerialization.data(withJSONObject: [
            "locations": locations, "selectedID": ids[0].uuidString, "activeIDs": [ids[0].uuidString], "fileMonitoringRequested": false,
            "showWindowAtLaunch": true, "calibrationMinutes": 4320, "historyRetentionDays": 7
        ] as [String: Any]).write(to: settings)
        let catalog = catalog()
        defer { catalog.prepareForTermination() }
        XCTAssertEqual(catalog.fileLocations.map(\.id), Array(ids[..<3]))
        XCTAssertEqual(catalog.fileLocations.map(\.storageID), Array(ids[..<3]))
        XCTAssertEqual(catalog.fileLocations.map(\.isEnabled), [true, true, false])
        catalog.appearance = .dark
        let stored = try DatasetRegistry.load(from: registry)
        XCTAssertEqual(stored.datasets.map(\.id), Array(ids[..<3]), "A disk whose capacity is recorded became a dataset")
        XCTAssertEqual(stored.datasets.map(\.root), names.map(path))
        XCTAssertEqual(stored.datasets.map(\.excludedPaths), names.map { [path($0) + "/skip"] })
        XCTAssertEqual(catalog.locations.first { $0.volumeUUID == "A-DISK" }?.kind, .disk)
    }

    func testSettingsSavedByTheOldVersionFindTheirDatasetAgain() throws {
        let first = catalog()
        let id = try first.addLocation(path: path("project"))
        first.setExcludedPaths([path("project/inner")], id: id)
        first.prepareForTermination()
        let dataset = UUID(), disk = UUID().uuidString
        try editLocations {
            $0["datasetID"] = dataset.uuidString
            $0["volumeUUID"] = disk
            $0["volumeRoot"] = "/project"
        }
        let second = catalog()
        second.appearance = .dark
        second.prepareForTermination()
        XCTAssertEqual(try DatasetRegistry.load(from: registry).datasets.last, .init(
            id: dataset, volumeUUID: disk, root: "/project", mountPath: base.path, excludedPaths: [path("project/inner")], locationIDs: [id]))

        try editLocations { location in
            XCTAssertNotNil(MonitorLocation.Kind(rawValue: location["kind"] as? String ?? ""))
            for key in ["id", "path", "isEnabled", "excludedPaths"] { XCTAssertNotNil(location[key], key) }
            location = location.filter { Self.oldKeys.contains($0.key) }
        }
        let third = catalog()
        defer { third.prepareForTermination() }
        XCTAssertEqual(third.fileLocations.map(\.id), [id])
        XCTAssertEqual(third.fileLocations.map(\.storageID), [dataset])
        XCTAssertEqual(third.fileLocations.map(\.volumeRoot), ["/project"])
    }

    func testLocationAddedAgainByTheOldVersionKeepsItsFiles() throws {
        let first = catalog()
        let id = try first.addLocation(path: path("project"))
        first.prepareForTermination()
        let added = UUID()
        try editLocations { location in
            location = location.filter { Self.oldKeys.contains($0.key) }
            location["id"] = added.uuidString
        }
        let second = catalog()
        second.appearance = .dark
        second.prepareForTermination()
        XCTAssertEqual(second.fileLocations.map(\.storageID), [added])
        XCTAssertEqual(try DatasetRegistry.load(from: registry).datasets.map(\.id), [id, added])
    }

    func testDatasetIsNotGuessedFromAnUnreadableRegistry() throws {
        let first = catalog()
        let id = try first.addLocation(path: path("project"))
        first.prepareForTermination()
        let dataset = UUID()
        try editLocations { $0["datasetID"] = dataset.uuidString }
        let second = catalog()
        second.appearance = .dark
        second.prepareForTermination()
        let readable = try Data(contentsOf: registry)
        try editLocations { location in location = location.filter { Self.oldKeys.contains($0.key) } }
        try Data("{".utf8).write(to: registry)
        let third = catalog()
        third.appearance = .light
        third.prepareForTermination()
        try readable.write(to: registry)
        let fourth = catalog()
        defer { fourth.prepareForTermination() }
        XCTAssertEqual(fourth.fileLocations.map(\.id), [id])
        XCTAssertEqual(fourth.fileLocations.map(\.storageID), [dataset])
    }

    func testRemovalDeletesOnlyTheFilesOfTheDataset() async throws {
        let catalog = catalog()
        defer { catalog.prepareForTermination() }
        let removed = try catalog.addLocation(path: path("project")), kept = try catalog.addLocation(path: path("notes"))
        let files = [removed, kept].map { MonitoringFiles(snapshot: catalog.snapshotURL(for: $0)) }
        try folder("state/locations")
        for file in files.flatMap({ [$0.snapshot, $0.history, $0.calibration] }) { try Data("x".utf8).write(to: file) }
        try catalog.removeLocation(removed)
        let deleted = await eventually { !FileManager.default.fileExists(atPath: files[0].calibration.path) }
        XCTAssertTrue(deleted)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: path("state/locations")).sorted(),
                       [files[1].snapshot, files[1].history, files[1].calibration].map(\.lastPathComponent).sorted())
        let listed = await eventually { (try? DatasetRegistry.load(from: self.registry))?.datasets.map(\.id) == [kept] }
        XCTAssertTrue(listed)
        let again = try catalog.addLocation(path: path("project"))
        XCTAssertNotEqual(again, removed)
        XCTAssertNotEqual(catalog.fileLocations.last?.storageID, removed)
    }

    func testRegistryFromANewerVersionIsNotReplaced() throws {
        for content in ["{", #"{"version":99,"datasets":[]}"#] {
            try Data(content.utf8).write(to: registry)
            let catalog = catalog()
            _ = try catalog.addLocation(path: path("project"))
            catalog.prepareForTermination()
            XCTAssertEqual(try String(contentsOf: registry, encoding: .utf8), content)
        }
    }

    func testFailedStopRetriesOriginalCheckpointOnQuit() async throws {
        let files = MonitoringFiles(snapshot: base.appendingPathComponent("state/one.shidx"))
        let writer = model(files, root: path("project"))
        writer.startMonitoring()
        let running = await eventually { writer.isMonitoring && !writer.isStarting }
        guard running else { return XCTFail("Writer did not start") }
        let manager = FileManager.default
        let blocker = files.calibration
        if manager.fileExists(atPath: blocker.path) { try manager.removeItem(at: blocker) }
        try manager.createDirectory(at: blocker, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: blocker.appendingPathComponent("item"))
        let stop = Date()
        writer.stopMonitoring(keepingResults: true, at: stop)
        let failed = await eventually { writer.errorText != nil || !writer.isStopping }
        XCTAssertTrue(failed)
        XCTAssertFalse(writer.canStartMonitoring)
        XCTAssertNotNil(writer.maintenance)
        let history = try Data(contentsOf: files.history)
        let quit = writer.terminationWork()
        do {
            try await quit()
            XCTFail("Must not acknowledge quit before the failed checkpoint commits")
        } catch {}
        try manager.removeItem(at: blocker)
        try await quit()
        XCTAssertTrue(manager.fileExists(atPath: blocker.path))
        XCTAssertEqual(try Data(contentsOf: files.history), history, "Retry only the unfinished calibration write")
        let saved = try XCTUnwrap(ChangeHistoryStore.load(from: files.history)?.activity)
        XCTAssertEqual(saved.saved.timeIntervalSince(stop), 0, accuracy: 0.001)
    }

    func testIndexCommitFailureKeepsTheLastChangeForQuitRetry() async throws {
        let state = base.appendingPathComponent("state")
        let files = MonitoringFiles(snapshot: state.appendingPathComponent("checkpoint.shidx"))
        let writer = model(files, root: path("project"))
        writer.startMonitoring()
        let running = await eventually { writer.canStopMonitoring }
        guard running else { return XCTFail("Writer did not start") }
        let controller = try XCTUnwrap(writer.controller)
        let manager = FileManager.default
        let previous = base.appendingPathComponent("saved-state")
        try manager.moveItem(at: state, to: previous)
        try Data("unwritable".utf8).write(to: state)
        let item = path("project/last")
        try Data("last".utf8).write(to: URL(fileURLWithPath: item))
        controller.process([FileSystemEvent(path: item, flags: 0x100, eventID: 0)])
        let stop = Date()
        writer.stopMonitoring(keepingResults: true, at: stop)
        let waiting = await eventually { writer.errorText != nil || !writer.isStopping }
        XCTAssertTrue(waiting && writer.isStopping)
        XCTAssertNotNil(controller.currentStatus().indexWriteIssue)
        let quit = writer.terminationWork()
        try manager.removeItem(at: state)
        try manager.moveItem(at: previous, to: state)
        try await quit()
        let snapshots = SnapshotStore()
        let reloaded = try snapshots.load(from: files.snapshot, expectedRoot: path("project"))
        XCTAssertNotNil(snapshots.store(from: reloaded).record(at: item))
        let saved = try XCTUnwrap(ChangeHistoryStore.load(from: files.history)?.activity)
        XCTAssertEqual(saved.saved.timeIntervalSince(stop), 0, accuracy: 0.001)
    }

    func testHistoryWriteFailurePreventsReopeningAndRetriesAfterRepair() async throws {
        let files = MonitoringFiles(snapshot: base.appendingPathComponent("state/retry.shidx"))
        let writer = model(files, root: path("project"))
        let other = model(files, root: path("project"))
        writer.startMonitoring()
        let running = await eventually { writer.canStopMonitoring }
        guard running else { return XCTFail("Writer did not start") }
        let manager = FileManager.default
        let backup = base.appendingPathComponent("prior")
        let exists = manager.fileExists(atPath: files.history.path)
        if exists { try manager.moveItem(at: files.history, to: backup) }
        try manager.createDirectory(at: files.history, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: files.history.appendingPathComponent("item"))
        let stop = Date()
        writer.stopMonitoring(keepingResults: true, at: stop)
        let waiting = await eventually { writer.errorText != nil || !writer.isStopping }
        XCTAssertTrue(waiting && writer.isStopping)
        other.startMonitoring()
        let refused = await eventually { !other.isStarting }
        XCTAssertTrue(refused && !other.isMonitoring)
        XCTAssertNotNil(other.errorText)
        try manager.removeItem(at: files.history)
        if exists { try manager.moveItem(at: backup, to: files.history) }
        let retried = await eventually { writer.canStartMonitoring }
        XCTAssertTrue(retried)
        XCTAssertNil(writer.errorText)
        XCTAssertNil(writer.maintenance)
        let saved = try XCTUnwrap(ChangeHistoryStore.load(from: files.history)?.activity)
        XCTAssertEqual(saved.saved.timeIntervalSince(stop), 0, accuracy: 0.001)
        other.startMonitoring()
        let reopened = await eventually { other.canStopMonitoring }
        XCTAssertTrue(reopened)
        try await other.terminationWork()()
    }

    func testFailedScopeSaveLeavesLiveWriterAndRulesUntouched() async throws {
        let value = catalog()
        let id = try value.addLocation(path: path("project"))
        let started = await value.startFolderMonitoring()
        let writer = try XCTUnwrap(value.model(for: id))
        let running = await eventually { writer.canStopMonitoring }
        guard started && running else { return XCTFail("Writer did not start") }
        let original = try XCTUnwrap(writer.controller)
        let location = try XCTUnwrap(value.fileLocations.first)
        let manager = FileManager.default
        let previous = try Data(contentsOf: settings)
        try manager.removeItem(at: settings)
        try manager.createDirectory(at: settings, withIntermediateDirectories: false)
        try previous.write(to: settings.appendingPathComponent("original"))
        value.setExcludedPaths([path("project/inner")], id: id)
        value.setLocationEnabled(false, id: id)
        value.stopFolderMonitoring()
        XCTAssertThrowsError(try value.removeLocation(id))
        XCTAssertTrue(value.scopeSaveFailed)
        XCTAssertTrue(value.fileMonitoringRequested)
        XCTAssertEqual(value.fileLocations, [location])
        XCTAssertTrue(writer.controller === original)
        XCTAssertTrue(original.currentStatus().isWatching)
        try manager.removeItem(at: settings)
        try previous.write(to: settings)
        value.stopFolderMonitoring()
        XCTAssertFalse(value.scopeSaveFailed)
        let stopped = await eventually { writer.canStartMonitoring }
        XCTAssertTrue(stopped)
        XCTAssertFalse(value.fileMonitoringRequested)
        for save in value.beginTermination() { try await save() }
        let reopened = catalog()
        XCTAssertEqual(reopened.fileLocations, [location])
        XCTAssertFalse(reopened.fileMonitoringRequested)
        for save in reopened.beginTermination() { try await save() }
    }

    func testLateServiceResponseDoesNotConfirmNewerSettings() async throws {
        let value = catalog()
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        value.confirmScope { for await _ in stream {} }
        XCTAssertEqual(value.scopeConfirmation, .waiting)
        value.confirmScope { throw CancellationError() }
        let refused = await eventually { value.scopeConfirmation == .failed }
        XCTAssertTrue(refused)
        continuation.finish()
        await Task.yield()
        XCTAssertEqual(value.scopeConfirmation, .failed)
        value.confirmScope {}
        let confirmed = await eventually { value.scopeConfirmation == nil }
        XCTAssertTrue(confirmed)
        for work in value.beginTermination() { try await work() }
    }

    func testOneWriterInTheAppAndTheService() async throws {
        let files = MonitoringFiles(snapshot: base.appendingPathComponent("state/one.shidx"))
        let root = path("project")
        let first = model(files, root: root), second = model(files, root: root)
        let service = DailyMonitor(root: root, snapshotURL: files.snapshot, calibrationInterval: 86_400, historyRetentionDays: 7,
                                   lowIOCalibration: true, fseventsLatency: 0.05, excludedPaths: [],
                                   diagnosticRecorder: DiagnosticsRecorder(rotatingAt: base.appendingPathComponent("log.jsonl"),
                                                                           limitBytes: 8192, enabled: false))
        first.startMonitoring()
        let running = await eventually { first.isMonitoring && !first.isStarting }
        XCTAssertTrue(running)
        second.startMonitoring()
        service.startMonitoring()
        let refused = await eventually { !second.isMonitoring && !service.isMonitoring }
        XCTAssertTrue(refused)
        XCTAssertNotNil(second.errorText)
        XCTAssertEqual(first.monitoringStatus?.isWatching, true)

        first.stopMonitoring()
        let stopped = await eventually { !first.isStopping }
        XCTAssertTrue(stopped)
        service.startMonitoring()
        let taken = await eventually { service.isMonitoring && !service.isStarting }
        XCTAssertTrue(taken)
        try await service.close()
        second.startMonitoring()
        let returned = await eventually { second.isMonitoring && !second.isStarting }
        XCTAssertTrue(returned)
        second.prepareForTermination()
    }

    func testCancelledStartMakesWayForTheNext() async throws {
        let files = MonitoringFiles(snapshot: base.appendingPathComponent("state/one.shidx"))
        for _ in 0..<5 {
            let cancelled = model(files, root: path("project"))
            cancelled.startMonitoring()
            // Keeps the model from taking over the session that opens meanwhile.
            Thread.sleep(forTimeInterval: 0.2)
            cancelled.stopMonitoring()
            let stopped = await eventually { !cancelled.isStopping }
            XCTAssertTrue(stopped)
            let next = model(files, root: path("project"))
            next.startMonitoring()
            let running = await eventually { next.isMonitoring && !next.isStarting }
            XCTAssertTrue(running)
            next.prepareForTermination()
        }
    }
}
