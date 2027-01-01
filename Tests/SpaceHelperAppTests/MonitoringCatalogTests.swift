import AppKit
import Combine
import os
import XCTest
@testable import SpaceHelperApp
@testable import SpaceHelperCore
@testable import SpaceHelperEngine

@MainActor
final class MonitoringCatalogTests: XCTestCase {
    func testMonitoringLocations() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("space-helper-scopes-\(UUID())")
            .resolvingSymlinksInPath()
        let settings = folder.appendingPathComponent("state/settings.json")
        let legacySettings = folder.appendingPathComponent("legacy/settings.json")
        let parent = folder.appendingPathComponent("project")
        let child = parent.appendingPathComponent("ui")
        let second = folder.appendingPathComponent("notes")
        let outside = folder.appendingPathComponent("ignored")
        defer { try? FileManager.default.removeItem(at: folder) }
        for directory in [child, second, outside] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("example".utf8).write(to: directory.appendingPathComponent("file"))
        }
        try FileManager.default.createDirectory(at: legacySettings.deletingLastPathComponent(), withIntermediateDirectories: true)
        let rootID = UUID()
        let oldSettings: [String: Any] = [
            "locations": [
                ["id": rootID.uuidString, "path": "/", "kind": "startupVolume", "isEnabled": true, "excludedPaths": []],
                ["id": UUID().uuidString, "path": outside.path, "kind": "customDirectory", "isEnabled": true, "excludedPaths": []]
            ],
            "selectedID": rootID.uuidString, "activeIDs": [rootID.uuidString],
            "showWindowAtLaunch": true, "calibrationMinutes": 4320, "historyRetentionDays": 7
        ]
        try JSONSerialization.data(withJSONObject: oldSettings).write(to: legacySettings)
        let legacy = MonitoringCatalog(settingsURL: legacySettings, migrateLegacyDefaults: false,
                                       diskAccessProbe: { .denied }, mountedDisks: { [.startup] })
        defer { legacy.prepareForTermination() }
        guard legacy.fileMonitoringRequested, legacy.enabledFileLocations.map(\.id) == [rootID],
              legacy.selectedID == rootID, legacy.selectedModel.rootPath == "/",
              legacy.mountedDiskLocations.map(\.id) == [MountedDisk.startup.location.id],
              legacy.fileLocations.count == 2 else {
            throw Failure("Legacy monitoring lost the root index identity or enabled an idle location")
        }
        let copiedSettings = legacySettings.deletingLastPathComponent().appendingPathComponent("future.json")
        var future = oldSettings
        future["interfaceScale"] = 107
        try JSONSerialization.data(withJSONObject: future).write(to: copiedSettings)
        let compatible = MonitoringCatalog(settingsURL: copiedSettings, migrateLegacyDefaults: false,
                                           diskAccessProbe: { .denied }, mountedDisks: { [.startup] })
        compatible.appearance = .dark
        compatible.prepareForTermination()
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: copiedSettings)) as? [String: Any]
        guard compatible.interfaceScale == .actual, (saved?["locations"] as? [Any])?.count == 2 else {
            throw Failure("An unsupported display preference erased the monitoring locations")
        }
        let broken = Data("{".utf8)
        try broken.write(to: copiedSettings)
        let protected = MonitoringCatalog(settingsURL: copiedSettings, migrateLegacyDefaults: false,
                                          diskAccessProbe: { .denied }, mountedDisks: { [.startup] })
        protected.appearance = .dark
        protected.prepareForTermination()
        guard try Data(contentsOf: copiedSettings) == broken else { throw Failure("Unreadable settings were overwritten") }

        let access = OSAllocatedUnfairLock(initialState: (status: DiskAccessStatus.granted, probes: 0))
        var mounted = [MountedDisk.startup]
        let catalog = MonitoringCatalog(settingsURL: settings, migrateLegacyDefaults: false, diskAccessProbe: {
            access.withLock { $0.probes += 1; return $0.status }
        }, recheckDelay: .milliseconds(5), mountedDisks: { mounted })
        defer { catalog.prepareForTermination() }
        let automaticDiskID = catalog.selectedID
        guard catalog.fileLocations.isEmpty, catalog.selectedLocation.kind == .startupVolume,
              catalog.currentModel?.isMonitoring == false, catalog.currentModel?.totalCapacity ?? 0 > 0,
              await !catalog.startFolderMonitoring(), access.withLock({ $0.probes }) == 0,
              !FileManager.default.fileExists(atPath: catalog.snapshotURL(for: automaticDiskID).path),
              await eventually({ !catalog.volumeHistory.reports.isEmpty }) else {
            throw Failure("Automatic disk information required file access or did not report capacity")
        }
        let removable = MountedDisk(path: outside.path, name: "Test Disk", volumeUUID: "temporary-disk")
        mounted.append(removable)
        catalog.refreshMountedDisks()
        guard catalog.mountedDiskLocations.contains(where: { $0.id == removable.location.id }), catalog.fileLocations.isEmpty else {
            throw Failure("Newly mounted disks did not appear separately from file locations")
        }
        catalog.select(removable.location.id)
        guard catalog.selectedID == automaticDiskID else {
            throw Failure("The monitoring location selector accepted a disk")
        }
        catalog.statusItemPreferences.selectedIcon = .ring
        catalog.statusItemPreferences.display = .iconOnly
        catalog.statusItemPreferences.diskID = removable.location.id
        // This simulated disk is a folder on the startup volume. It has no
        // passive mount sample, so reading capacity from its path would
        // silently show the startup volume's space.
        XCTAssertNil(catalog.statusItemReadings.usage)
        let diskHistory = try XCTUnwrap(catalog.model(for: removable.location.id)?.capacityHistory)
        let sample = VolumeCapacitySample(date: Date(), available: 25, used: [:], capacity: 100)
        let report = VolumeCapacityReport(from: sample.date, latest: sample, latestOccupiedBytes: 75,
                                          occupiedChange: nil, availableChange: nil, usedChanges: [:],
                                          segments: [], complete: false)
        diskHistory.update([.hour: report], historyStart: sample.date)
        guard catalog.statusItemReadings.total == 100, catalog.statusItemReadings.free == 25,
              catalog.statusItemReadings.usage != nil else {
            throw Failure("The ring did not read the selected mounted disk")
        }
        mounted.removeLast()
        catalog.refreshMountedDisks()
        guard catalog.statusItemReadings.usage == nil else {
            throw Failure("An unmounted disk was silently replaced by startup disk readings")
        }
        catalog.statusItemPreferences = StatusItemPreferences()
        guard catalog.selectedID == automaticDiskID, catalog.model(for: removable.location.id) == nil else {
            throw Failure("Removing a discovered disk did not restore the startup disk selection")
        }
        let parentID = try catalog.addLocation(path: parent.path, name: "开发", selectAfterAdding: false)
        guard catalog.selectedID == parentID else {
            throw Failure("The first folder added in settings did not replace the disk overview")
        }
        catalog.setLocationEnabled(false, id: parentID)
        guard catalog.selectedID == automaticDiskID else {
            throw Failure("Disabling the last folder did not restore the disk overview")
        }
        catalog.setLocationEnabled(true, id: parentID)
        guard catalog.selectedID == parentID else {
            throw Failure("Re-enabling the only folder did not restore its dashboard")
        }
        let childID = try catalog.addLocation(path: child.path, name: "界面项目")
        let secondID = try catalog.addLocation(path: second.path)
        catalog.setLocationEnabled(false, id: secondID)
        catalog.select(automaticDiskID)
        guard catalog.selectedID == parentID, catalog.enabledFileLocations.map(\.id) == [parentID, childID],
              let first = catalog.model(for: parentID), let nested = catalog.model(for: childID),
              let disabled = catalog.model(for: secondID), !first.isMonitoring,
              await catalog.startFolderMonitoring(), access.withLock({ $0.probes }) == 1 else {
            throw Failure("Global monitoring did not start with an enabled folder selected")
        }
        catalog.select(childID)
        guard catalog.selectedID == childID,
              await eventually({ first.canStopMonitoring && nested.canStopMonitoring && nested.results.count == 1 }),
              !disabled.isMonitoring else {
            throw Failure("Global monitoring did not respect enabled locations")
        }
        access.withLock { $0.status = .inconclusive }
        guard await catalog.verifyDiskAccess().isGranted, first.isMonitoring, nested.isMonitoring else {
            throw Failure("An unclear access check stopped monitoring")
        }
        access.withLock { $0.status = .denied }
        await catalog.verifyDiskAccess()
        guard catalog.fileMonitoringRequested, await eventually({ !first.isStopping && !nested.isStopping }),
              !first.isMonitoring, !nested.isMonitoring else { throw Failure("Permission pause lost user intent") }
        access.withLock { $0.status = .granted }
        await catalog.verifyDiskAccess()
        guard await eventually({ first.canStopMonitoring && nested.canStopMonitoring && nested.results.count == 1 && nested.monitoringStatus?.eventQueueCaughtUp == true }) else {
            throw Failure("Permission recheck did not resume monitoring")
        }
        try Data(repeating: 1, count: 65536).write(to: child.appendingPathComponent("file-new"))
        for _ in 0..<80 where nested.directoryRatePerSecond <= 0 {
            try await Task.sleep(for: .milliseconds(100))
            nested.refresh()
            await nested.waitForContent()
        }
        guard nested.intervalChangeBytes > 0, nested.directoryRatePerSecond > 0, nested.results.count == 2 else {
            throw Failure("Missing activity before stop rows=\(nested.results.count) net=\(nested.intervalChangeBytes) rate=\(nested.directoryRatePerSecond)")
        }
        let rows = nested.results
        let totals = nested.totals
        catalog.stopFolderMonitoring()
        guard await eventually({ !first.isStopping && !nested.isStopping && !nested.isLoading }),
              let stoppedAt = nested.stoppedAt, first.stoppedAt == stoppedAt,
              nested.results == rows, nested.totals == totals, !nested.isMonitoring,
              !catalog.fileMonitoringRequested, catalog.activeCapacityIDs.contains(automaticDiskID) else {
            throw Failure("Global stop lost saved results or affected the disk")
        }
        try Data("change while stopped".utf8).write(to: child.appendingPathComponent("later"))
        let restored = MonitoringCatalog(settingsURL: settings, migrateLegacyDefaults: false,
                                         diskAccessProbe: { .denied }, mountedDisks: { [.startup] })
        defer { restored.prepareForTermination() }
        restored.restoreMonitoring()
        guard await eventually({ restored.currentModel?.canBrowseIndex == true && restored.currentModel?.isLoading == false }),
              !restored.fileMonitoringRequested, restored.currentModel?.stoppedAt == stoppedAt,
              restored.currentModel?.results == rows, restored.currentModel?.totals == totals,
              restored.currentModel?.isMonitoring == false else {
            throw Failure("Opening stopped results from disk required authorization or lost the stop checkpoint")
        }
        guard await eventually({
            restored.currentModel?.intervalChangeBytes == nested.intervalChangeBytes &&
            restored.currentModel?.directoryRatePerSecond == nested.directoryRatePerSecond &&
            restored.currentModel?.sessionChangeBytes == nested.sessionChangeBytes
        }), nested.intervalChangeBytes > 0 else { throw Failure("Stopped activity changed after reopening") }
        await catalog.verifyDiskAccess()
        guard !catalog.fileMonitoringRequested, !nested.isMonitoring else { throw Failure("User stop was overridden") }
        restored.currentModel?.query = "file"
        restored.currentModel?.refresh()
        guard await eventually({ restored.currentModel?.isLoading == false }),
              restored.currentModel?.results.map(\.id) == rows.map(\.id) else {
            throw Failure("Searching the stopped index did not return the last result: \(restored.currentModel?.results.map(\.id) ?? [])")
        }
    }

    /// Answers access checks from a script, then keeps granting access.
    private func scripted(_ script: OSAllocatedUnfairLock<[DiskAccessStatus]>) -> @Sendable () -> DiskAccessStatus {
        { script.withLock { $0.isEmpty ? .granted : $0.removeFirst() } }
    }

    func testRestoredMonitoringOutlivesFailedAccessChecks() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("space-helper-access-\(UUID())")
        let root = workspace.appendingPathComponent("input")
        let settings = workspace.appendingPathComponent("data/settings.json")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        try Data("one".utf8).write(to: root.appendingPathComponent("file"))
        let script = OSAllocatedUnfairLock(initialState: [DiskAccessStatus]())
        func open() -> MonitoringCatalog {
            MonitoringCatalog(settingsURL: settings, migrateLegacyDefaults: false, diskAccessProbe: scripted(script),
                              recheckDelay: .milliseconds(5), mountedDisks: { [] })
        }
        func acknowledged() throws -> Bool? {
            try JSONDecoder().decode(StoredMonitoringSettings.self, from: Data(contentsOf: settings)).fullDiskAccessAcknowledged
        }
        let first = open()
        try first.addLocation(path: root.path)
        // Nothing is monitored yet, so a failure is answered without another attempt.
        script.withLock { $0 = [.denied] }
        let refused = await first.startFolderMonitoring()
        XCTAssertFalse(refused)
        let started = await first.startFolderMonitoring()
        XCTAssertTrue(started)
        let running = await eventually { first.currentModel?.canStopMonitoring == true }
        XCTAssertTrue(running)
        script.withLock { $0 = [.denied, .denied] }
        let kept = await first.verifyDiskAccess()
        XCTAssertEqual(kept, .granted)
        XCTAssertEqual(first.currentModel?.isMonitoring, true)
        for save in first.beginTermination() { try await save() }

        for failures in [[DiskAccessStatus.denied], [.inconclusive, .denied]] {
            script.withLock { $0 = failures }
            let next = open()
            next.restoreMonitoring()
            XCTAssertNil(next.accessWarning)
            let resumed = await eventually { next.currentModel?.canStopMonitoring == true }
            XCTAssertTrue(resumed)
            XCTAssertNil(next.accessWarning)
            XCTAssertEqual(try acknowledged(), true)
            for save in next.beginTermination() { try await save() }
        }

        // The background service reads the saved flag: only a denial may clear it.
        let unconfirmed: [([DiskAccessStatus], Bool)] = [
            ([.inconclusive, .inconclusive, .denied], true), ([.denied, .denied, .denied], false)
        ]
        for (failures, flag) in unconfirmed {
            script.withLock { $0 = failures }
            let last = open()
            last.restoreMonitoring()
            let warned = await eventually { last.accessWarning != nil }
            XCTAssertTrue(warned)
            XCTAssertEqual(last.currentModel?.isMonitoring, false)
            XCTAssertTrue(last.fileMonitoringRequested)
            XCTAssertEqual(try acknowledged(), flag)
            for save in last.beginTermination() { try await save() }
        }
    }

    func testSimultaneousAccessChecksShareOneResult() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("space-helper-access-\(UUID())")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let state = OSAllocatedUnfairLock(initialState: (checks: 0, onMain: false))
        let gate = DispatchSemaphore(value: 0)
        let catalog = MonitoringCatalog(settingsURL: workspace.appendingPathComponent("settings.json"),
                                        migrateLegacyDefaults: false, diskAccessProbe: {
            let main = Thread.isMainThread
            state.withLock { $0.checks += 1; $0.onMain = $0.onMain || main }
            _ = gate.wait(timeout: .now() + 10)
            return .granted
        }, mountedDisks: { [] })
        defer { catalog.prepareForTermination() }
        var results: [DiskAccessStatus] = [], asked = 0
        for _ in 1...2 {
            Task {
                asked += 1
                results.append(await catalog.verifyDiskAccess())
            }
        }
        let waiting = await eventually { asked == 2 && state.withLock { $0.checks } == 1 }
        XCTAssertTrue(waiting)
        gate.signal()
        let answered = await eventually { results.count == 2 }
        XCTAssertTrue(answered)
        XCTAssertEqual(results, [.granted, .granted])
        XCTAssertEqual(state.withLock { $0.checks }, 1)
        XCTAssertFalse(state.withLock { $0.onMain })
        gate.signal()
        await catalog.verifyDiskAccess()
        XCTAssertEqual(state.withLock { $0.checks }, 2)
    }

    func testStoppingOrRemovingDuringTheAccessCheckPreventsTheStart() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("space-helper-access-\(UUID())")
        let root = workspace.appendingPathComponent("input")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        for (index, interrupt) in [{ (catalog: MonitoringCatalog, _: UUID) in catalog.stopFolderMonitoring() },
                                   { (catalog, id) in try catalog.removeLocation(id) }].enumerated() {
            let settings = workspace.appendingPathComponent("data-\(index)/settings.json")
            let first = MonitoringCatalog(settingsURL: settings, migrateLegacyDefaults: false,
                                          diskAccessProbe: { .granted }, mountedDisks: { [] })
            let id = try first.addLocation(path: root.path)
            let started = await first.startFolderMonitoring()
            XCTAssertTrue(started)
            for save in first.beginTermination() { try await save() }

            let gate = DispatchSemaphore(value: 0)
            let checks = OSAllocatedUnfairLock(initialState: 0)
            let next = MonitoringCatalog(settingsURL: settings, migrateLegacyDefaults: false, diskAccessProbe: {
                checks.withLock { $0 += 1 }
                _ = gate.wait(timeout: .now() + 10)
                return .granted
            }, mountedDisks: { [] })
            let model = try XCTUnwrap(next.model(for: id))
            next.restoreMonitoring()
            let waiting = await eventually { checks.withLock { $0 } == 1 }
            XCTAssertTrue(waiting)
            try interrupt(next, id)
            gate.signal()
            let checked = await eventually { next.diskAccessStatus == .granted }
            XCTAssertTrue(checked)
            XCTAssertFalse(model.isMonitoring)
            XCTAssertFalse(next.fileMonitoringRequested)
            for save in next.beginTermination() { try await save() }
        }
    }

    func testSettingsAndLocationLifecycle() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("space-helper-catalog-test-\(UUID().uuidString)")
        let firstRoot = workspace.appendingPathComponent("fixture")
        defer { try? FileManager.default.removeItem(at: workspace) }
        try FileManager.default.createDirectory(at: firstRoot.appendingPathComponent("folder"), withIntermediateDirectories: true)
        for name in ["alpha.txt", "gamma.txt", "folder/beta.bin"] {
            try Data(name.utf8).write(to: firstRoot.appendingPathComponent(name))
        }
        let secondRoot = firstRoot.deletingLastPathComponent().appendingPathComponent("space-helper-catalog-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: secondRoot) }
        try FileManager.default.createDirectory(at: secondRoot, withIntermediateDirectories: true)
        try Data("second".utf8).write(to: secondRoot.appendingPathComponent("second.txt"))
        let settingsURL = firstRoot.deletingLastPathComponent().appendingPathComponent("space-helper-settings-\(UUID().uuidString)/settings.json")
        defer { try? FileManager.default.removeItem(at: settingsURL.deletingLastPathComponent()) }
        // Fixed probe results keep the test independent of the host's Full Disk Access.
        let hostDiskAccess = OSAllocatedUnfairLock(initialState: DiskAccessStatus.denied)
        let catalog = MonitoringCatalog(
            settingsURL: settingsURL,
            migrateLegacyDefaults: false,
            diskAccessProbe: { hostDiskAccess.withLock { $0 } },
            mountedDisks: { [] }
        )
        defer { catalog.prepareForTermination() }
        guard catalog.locations.isEmpty, catalog.currentModel == nil else {
            throw Failure("SpaceHelperApp installed a default monitoring location")
        }
        let disabledRoot = firstRoot.deletingLastPathComponent().appendingPathComponent("space-helper-disabled-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: disabledRoot) }
        try FileManager.default.createDirectory(at: disabledRoot, withIntermediateDirectories: false)
        let disabledID = try catalog.addLocation(path: disabledRoot.path)
        catalog.setLocationEnabled(false, id: disabledID)
        let one = 1, many = 2
        guard catalog.interfaceLanguage == .simplifiedChinese, catalog.appearance == .system, catalog.appIcon == .ember,
              InterfaceLanguage.english.text("\(one) 项") == "1 item",
              InterfaceLanguage.english.text("\(many) 项") == "2 items",
              InterfaceLanguage.simplifiedChinese.text("\(one) 项") == "1 项" else {
            throw Failure("SpaceHelperApp interface language resources self-test failed")
        }
        do {
            try catalog.addLocation(path: firstRoot.path, name: "  工作目录  ")
            let selected = catalog.selectedID
            let backgroundID = try catalog.addLocation(path: secondRoot.path, selectAfterAdding: false)
            try await checkCatalogPresentation(catalog, backgroundID: backgroundID)
            guard catalog.selectedID == selected,
                  catalog.selectedLocation.displayName(in: .simplifiedChinese) == "工作目录" else {
                throw Failure("Adding a named location did not preserve the dashboard selection or trim the name")
            }
        } catch {
            throw Failure("SpaceHelperApp add location self-test failed: \(error)")
        }
        guard let firstID = catalog.locations.first(where: { $0.path == firstRoot.path })?.id,
              let secondID = catalog.locations.first(where: { $0.path == secondRoot.path })?.id,
              let disabledIDForTests = catalog.fileLocations.first(where: { !$0.isEnabled })?.id,
              let firstModel = catalog.model(for: firstID),
              let disabledModel = catalog.model(for: disabledIDForTests) else {
            throw Failure("SpaceHelperApp location identity self-test failed")
        }
        // Clearing history from settings must also work before this location has started in the current run.
        let inactiveSnapshot = catalog.snapshotURL(for: disabledIDForTests)
        let inactiveHistory = ChangeHistoryStore.activityURL(for: inactiveSnapshot)
        let legacyHistory = ChangeHistoryStore.legacyURL(for: inactiveSnapshot)
        let selectedHistory = ChangeHistoryStore.activityURL(for: catalog.snapshotURL(for: firstID))
        for url in [inactiveHistory, legacyHistory, selectedHistory] {
            try ChangeHistoryStore.saveSync(StoredChangeHistory(), to: url)
        }
        disabledModel.clearChangeHistory()
        guard catalog.selectedID == firstID,
              await eventually({
                  !FileManager.default.fileExists(atPath: inactiveHistory.path)
                      && !FileManager.default.fileExists(atPath: legacyHistory.path)
              }),
              FileManager.default.fileExists(atPath: selectedHistory.path) else {
            throw Failure("Clearing inactive location history affected the wrong location")
        }
        ChangeHistoryStore.delete(at: selectedHistory)
        catalog.select(disabledIDForTests)
        guard catalog.selectedID == firstID, !catalog.enabledFileLocations.contains(where: { $0.id == disabledIDForTests }) else {
            throw Failure("A disabled folder appeared in the main window")
        }
        catalog.select(firstID)
        await catalog.startFolderMonitoring()
        guard !catalog.selectedModel.isMonitoring,
              !catalog.fullDiskAccessAcknowledged,
              catalog.diskAccessStatus == .denied else {
            throw Failure("SpaceHelperApp missing full disk access start self-test failed")
        }
        hostDiskAccess.withLock { $0 = .inconclusive }
        await catalog.startFolderMonitoring()
        guard !catalog.selectedModel.isMonitoring, catalog.diskAccessStatus == .inconclusive else {
            throw Failure("SpaceHelperApp inconclusive disk access start self-test failed")
        }
        hostDiskAccess.withLock { $0 = .granted }
        await catalog.startFolderMonitoring()
        guard catalog.selectedModel.isStarting, !catalog.selectedModel.isStopping,
              catalog.fullDiskAccessAcknowledged, catalog.diskAccessStatus == .granted else {
            throw Failure("SpaceHelperApp verified full disk access self-test failed")
        }
        guard await eventually({ !catalog.selectedModel.isLoading && catalog.selectedModel.recordsCount == 5 }) else {
            throw Failure("SpaceHelperApp first location self-test failed: records=\(catalog.selectedModel.recordsCount) loading=\(catalog.selectedModel.isLoading) monitoring=\(catalog.selectedModel.isMonitoring) status=\(catalog.selectedModel.statusText) error=\(String(describing: catalog.selectedModel.errorMessage))")
        }
        catalog.select(secondID)
        guard await eventually({ !catalog.selectedModel.isLoading && catalog.selectedModel.recordsCount == 2 }) else {
            throw Failure("SpaceHelperApp second location self-test failed")
        }
        try catalog.addLocation(path: firstRoot.path, name: "项目目录", selectAfterAdding: false)
        guard catalog.locations.count == 3, catalog.model(for: firstID) === firstModel,
              firstModel.isMonitoring, catalog.selectedID == secondID else {
            throw Failure("Naming an existing location replaced or restarted its monitor")
        }
        guard catalog.fileEventLatency == .standard else { throw Failure("File event latency did not default to 200 ms") }
        let secondModel = catalog.selectedModel
        catalog.fileEventLatency = .responsive
        guard firstModel.fseventsLatency == 0.12, secondModel.fseventsLatency == 0.12,
              !firstModel.isMonitoring, !secondModel.isMonitoring, !disabledModel.isMonitoring else {
            throw Failure("File event latency did not restart both active locations")
        }
        guard await eventually({
            firstModel.canCalibrate && secondModel.canCalibrate && firstModel.recordsCount == 5 && secondModel.recordsCount == 2
        }), !disabledModel.isMonitoring else {
            throw Failure("Changing file event latency did not restore the active locations")
        }
        firstModel.calibrate()
        guard firstModel.isCalibrating, !catalog.selectedModel.isCalibrating, catalog.selectedID == secondID,
              await eventually({ !firstModel.isCalibrating && firstModel.statusText == "校准完成" }) else {
            throw Failure("Calibrating a settings target affected the dashboard location")
        }
        catalog.setExcludedPaths([firstRoot.appendingPathComponent("folder").path], id: firstID)
        catalog.select(firstID)
        guard await eventually({ !catalog.selectedModel.isLoading && catalog.selectedModel.recordsCount == 3 && !catalog.selectedModel.isStopping }) else {
            throw Failure("SpaceHelperApp location exclusion self-test failed: records=\(catalog.selectedModel.recordsCount)")
        }
        catalog.setExcludedPaths([], id: firstID)
        guard await eventually({ !catalog.selectedModel.isLoading && catalog.selectedModel.recordsCount == 5 }) else {
            throw Failure("Removed exclusion did not restore existing files")
        }
        let settingsBefore = try? FileManager.default.attributesOfItem(atPath: settingsURL.path)
        for index in 0..<8 {
            catalog.selectedModel.query = "no-match-\(index)"
            catalog.selectedModel.refresh()
            guard await eventually({ !catalog.selectedModel.isLoading }) else { throw Failure("Query timeout") }
        }
        let settingsAfter = try? FileManager.default.attributesOfItem(atPath: settingsURL.path)
        guard let before = settingsBefore?[.systemFileNumber] as? NSNumber,
              before == settingsAfter?[.systemFileNumber] as? NSNumber,
              settingsBefore?[.modificationDate] as? Date == settingsAfter?[.modificationDate] as? Date else {
            throw Failure("Searching rewrote settings")
        }
        catalog.setExcludedPaths([firstRoot.appendingPathComponent("folder").path], id: firstID)
        catalog.setLocationEnabled(false, id: firstID)
        guard await eventually({ !firstModel.isStopping }), !firstModel.isMonitoring else {
            throw Failure("Queued rule change restarted a disabled location")
        }
        catalog.setLocationEnabled(true, id: firstID)
        catalog.select(firstID)
        guard await eventually({ !catalog.selectedModel.isLoading && catalog.selectedModel.recordsCount == 3 }) else {
            throw Failure("Could not restart the first location")
        }
        let selectedModel = catalog.selectedModel
        catalog.interfaceLanguage = .english
        catalog.appearance = .dark
        catalog.appIcon = .signal
        guard catalog.selectedModel === selectedModel, selectedModel.isMonitoring else {
            throw Failure("Changing language or appearance restarted monitoring")
        }
        try await verifyLiveDiagnostics(catalog: catalog, settingsURL: settingsURL)
        let volumeLog = catalog.diagnosticsDirectory.appendingPathComponent("volume-capacity.jsonl")
        let eventLog = catalog.diagnosticsDirectory.appendingPathComponent("monitor-\(firstID.uuidString).jsonl")
        let probe = firstRoot.appendingPathComponent("diagnostic-probe.txt")
        try Data("diagnostic".utf8).write(to: probe)
        guard await eventually({
            (try? String(contentsOf: volumeLog, encoding: .utf8).contains("availableBytes")) == true
                && (try? String(contentsOf: eventLog, encoding: .utf8).contains("receivedThroughEventID")) == true
        }), catalog.selectedModel === selectedModel, selectedModel.isMonitoring else {
            throw Failure("Enabling diagnostics in settings failed during live monitoring")
        }
        try FileManager.default.removeItem(at: probe)
        guard await eventually({ selectedModel.recordsCount == 3 }) else {
            throw Failure("Diagnostic probe cleanup was not indexed")
        }
        for number in 1...14 { catalog.rememberSearch("search-\(number)") }
        catalog.rememberSearch("  search-7  ")
        catalog.rememberSearch("   ")
        let expectedSearchHistory = ["search-7"] + (3...14).reversed().filter { $0 != 7 }.map { "search-\($0)" }
        guard catalog.searchHistory == expectedSearchHistory else {
            throw Failure("Recent searches did not trim, deduplicate or respect the history limit")
        }
        guard catalog.dashboardView.rapidChangeDepth == .smart, catalog.dashboardView.rapidChangeDirection == .all,
              catalog.dashboardView.stableTrendAxis,
              catalog.dashboardView.folderRangeMB == 100, catalog.dashboardView.diskRangeMB == 1_000,
              catalog.dashboardView[.map] == .directory, catalog.dashboardView[.directory] == .directory,
              catalog.dashboardView[.changes] == .disk else {
            throw Failure("The initial dashboard did not combine folder contents with the disk trend")
        }
        catalog.dashboardView[.map] = .disk
        catalog.dashboardView.stableTrendAxis = false
        catalog.dashboardView.folderRangeMB = 137
        catalog.dashboardView.diskRangeMB = 0
        catalog.dashboardView[.changes] = .directory
        catalog.dashboardView.directoryMode = .analysis
        catalog.dashboardView.analysisSort.select(.allocated)
        catalog.dashboardView.rapidChangeDirection = .shrinkage
        catalog.dashboardView.rapidChangeDepth = .three
        catalog.dashboardView.rapidChangeSort.select(.name)
        guard let customThreshold = RapidChangeThreshold(rawValue: 137) else {
            throw Failure("A custom rapid change threshold was rejected")
        }
        catalog.rapidChangeThreshold = customThreshold
        catalog.spaceMapMinimumMB = 10
        let expectedDashboardView = catalog.dashboardView
        catalog.setExcludedPaths([], id: firstID)
        guard await eventually({ selectedModel.canCalibrate && selectedModel.recordsCount == 5 }) else {
            throw Failure("Could not restore the browse fixture before testing view preferences")
        }
        let browsePath = firstRoot.appendingPathComponent("folder").path
        let nestedDirectory = URL(fileURLWithPath: browsePath).appendingPathComponent("nested")
        let discardedHistory = firstRoot.appendingPathComponent("discarded")
        for directory in [nestedDirectory, discardedHistory] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        }
        guard await eventually({ selectedModel.recordsCount == 7 }) else {
            throw Failure("Could not index the navigation history fixtures")
        }
        selectedModel.openDirectory(discardedHistory.path)
        selectedModel.openDirectory(firstRoot.path)
        selectedModel.openDirectory(browsePath)
        selectedModel.openDirectory(nestedDirectory.path)
        guard await eventually({ selectedModel.canGoBack }) else {
            throw Failure("Could not navigate to the end of the breadcrumb")
        }
        selectedModel.goBack()
        selectedModel.changeInterval = .sixHours
        selectedModel.sort(by: .logical)
        selectedModel.sort(by: .logical)
        // NSMenu routes actions through NSApp, even without a running application.
        _ = NSApplication.shared
        let scope = FileSearchScope.directory
        guard scope.summary(count: 0, loading: true, language: .simplifiedChinese) == "此目录及子目录 · 正在搜索…",
              scope.summary(count: 0, loading: false, language: .simplifiedChinese) == "此目录及子目录 · 已显示 0 项",
              scope.summary(count: 9, loading: false, language: .english).hasSuffix("Showing 9"),
              scope.summary(count: IndexStore.activeSearchLimit, loading: false, language: .simplifiedChinese)
                == "此目录及子目录 · 已显示 100 项（上限）" else {
            throw Failure("Search summary did not reflect the current page")
        }
        let menu = SearchScopeMenu(model: selectedModel, language: .simplifiedChinese)
        let items = menu.items
        selectedModel.refresh()
        await selectedModel.waitForContent()
        guard items.map(\.title) == ["整个监控位置", "此目录及子目录"],
              items.allSatisfy({ $0.submenu == nil && $0.isEnabled }),
              items.map(\.state) == [.on, .off],
              menu.items.elementsEqual(items, by: { $0 === $1 }) else {
            throw Failure("Search scopes were nested or changed during a content refresh")
        }
        menu.performActionForItem(at: 1)
        let reopened = SearchScopeMenu(model: selectedModel, language: .english)
        guard selectedModel.searchScope == .directory, reopened.items.map(\.state) == [.off, .on] else {
            throw Failure("Search scope selection was not applied")
        }
        selectedModel.fuzzySearch = true
        selectedModel.query = "temporary-query"
        let removedDirectory = secondRoot.appendingPathComponent("removed")
        try FileManager.default.createDirectory(at: removedDirectory, withIntermediateDirectories: false)
        catalog.select(secondID)
        guard await eventually({ secondModel.results.contains { $0.id == removedDirectory.path } }) else {
            throw Failure("The directory to remove was not available to browse")
        }
        secondModel.openDirectory(removedDirectory.path)
        secondModel.changeInterval = .hour
        catalog.select(firstID)
        catalog.prepareForTermination()
        for directory in [removedDirectory, discardedHistory] {
            try FileManager.default.removeItem(at: directory)
        }
        try? await Task.sleep(for: .milliseconds(100))
        // This covers settings and snapshot restore, not host permissions.
        let restored = MonitoringCatalog(
            settingsURL: settingsURL,
            migrateLegacyDefaults: false,
            diskAccessProbe: { hostDiskAccess.withLock { $0 } },
            mountedDisks: { [] }
        )
        defer { restored.prepareForTermination() }
        guard restored.locations.count == 3, restored.fullDiskAccessAcknowledged,
              restored.interfaceLanguage == .english, restored.appearance == .dark, restored.appIcon == .signal,
              restored.diagnosticsEnabled,
              restored.searchHistory == expectedSearchHistory,
              restored.selectedID == firstID, restored.dashboardView == expectedDashboardView,
              !restored.dashboardView.stableTrendAxis, restored.dashboardView.folderRangeMB == 137,
              restored.dashboardView.diskRangeMB == 0,
              restored.rapidChangeThreshold == customThreshold, restored.spaceMapMinimumMB == 10,
              restored.selectedModel.changeInterval == .sixHours,
              restored.selectedModel.tableSortField == .logical, restored.selectedModel.tableAscending,
              restored.selectedModel.searchScope == .directory, restored.selectedModel.fuzzySearch,
              restored.selectedModel.query.isEmpty,
              restored.fileEventLatency == .responsive, restored.selectedModel.fseventsLatency == 0.12 else {
            throw Failure("SpaceHelperApp settings restore self-test failed")
        }
        restored.clearSearchHistory()
        let settings = try JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any]
        guard restored.searchHistory.isEmpty, settings?["searchHistory"] == nil else {
            throw Failure("Clearing recent searches did not clear the saved history")
        }
        restored.diagnosticsEnabled = false
        try await restored.clearDiagnostics()
        guard !FileManager.default.fileExists(atPath: volumeLog.path),
              !FileManager.default.fileExists(atPath: eventLog.path),
              FileManager.default.fileExists(atPath: selectedHistory.path) else {
            throw Failure("Clearing diagnostic logs failed or removed change history")
        }
        restored.restoreMonitoring()
        restored.select(firstID)
        guard restored.selectedLocation.displayName(in: .english) == "项目目录",
              await eventually({ !restored.selectedModel.isLoading && restored.selectedModel.recordsCount == 6 }),
              restored.selectedModel.currentDirectoryPath == browsePath,
              restored.selectedModel.canGoBack, restored.selectedModel.canGoForward,
              restored.selectedModel.previousDirectoryPath == firstRoot.path,
              restored.selectedModel.nextDirectoryPath == nestedDirectory.path,
              restored.selectedModel.directoryTrail.paths(from: firstRoot.path, through: browsePath)
                == [firstRoot.path, browsePath, nestedDirectory.path] else {
            throw Failure("SpaceHelperApp restored first location self-test failed")
        }
        restored.selectedModel.goForward()
        guard await eventually({ restored.selectedModel.canGoBack }),
              restored.selectedModel.currentDirectoryPath == nestedDirectory.path else {
            throw Failure("Forward navigation did not follow the restored history")
        }
        restored.selectedModel.goBack()
        guard await eventually({ restored.selectedModel.canGoBack }) else {
            throw Failure("Back navigation did not follow the restored history")
        }
        restored.selectedModel.goBack()
        guard await eventually({ restored.selectedModel.canGoForward }),
              restored.selectedModel.currentDirectoryPath == firstRoot.path, !restored.selectedModel.canGoBack,
              restored.selectedModel.viewPreferences.directoryPath == nil,
              restored.selectedModel.viewPreferences.directoryHistory?.forward.last == browsePath,
              restored.selectedModel.directoryTrail.paths(from: firstRoot.path, through: firstRoot.path)
                == [firstRoot.path, browsePath, nestedDirectory.path] else {
            throw Failure("Returning to the root lost history or kept a deleted entry")
        }
        restored.select(secondID)
        guard await eventually({ !restored.selectedModel.isLoading && restored.selectedModel.recordsCount == 2 }),
              restored.selectedModel.currentDirectoryPath == secondRoot.path,
              restored.selectedModel.viewPreferences.directoryPath == nil,
              restored.selectedModel.changeInterval == .hour,
              restored.selectedModel.searchScope == .location, !restored.selectedModel.fuzzySearch,
              restored.selectedModel.tableSortField == .allocated, !restored.selectedModel.tableAscending else {
            throw Failure("SpaceHelperApp restored second location self-test failed")
        }
        restored.setExcludedPaths([secondRoot.appendingPathComponent("second.txt").path], id: secondID)
        hostDiskAccess.withLock { $0 = .denied }
        guard await eventually({ restored.diskAccessStatus == .denied && !restored.selectedModel.isStopping }),
              !restored.selectedModel.isMonitoring else { throw Failure("Rule restart skipped the permission check") }

        let removedSnapshot = restored.snapshotURL(for: disabledIDForTests)
        let removedHistory = ChangeHistoryStore.activityURL(for: removedSnapshot)
        let recent = ChangeHistoryStore.recentURL(for: removedHistory)
        try Data("fixture".utf8).write(to: recent)
        try restored.removeLocation(disabledIDForTests)
        guard await eventually({ !FileManager.default.fileExists(atPath: recent.path) }),
              FileManager.default.fileExists(atPath: secondRoot.path) else {
            throw Failure("Removal left the recent checkpoint or deleted a monitored folder")
        }
        do {
            try restored.addLocation(path: secondRoot.appendingPathComponent("second.txt").path)
            throw Failure("A regular file was added as a folder location")
        } catch MonitorLocationError.invalidDirectory {}
    }

    private func checkCatalogPresentation(_ catalog: MonitoringCatalog, backgroundID: UUID) async throws {
        catalog.setWindowSection(nil)
        var publications = 0
        let subscription = catalog.objectWillChange.sink { publications += 1 }
        defer { subscription.cancel() }
        catalog.selectedModel.reportConfigurationError("hidden")
        try await Task.sleep(for: .milliseconds(100))
        guard publications == 0 else { throw Failure("Hidden window received a model update") }

        catalog.setWindowSection(.settings)
        publications = 0
        catalog.selectedModel.reportConfigurationError("first")
        catalog.selectedModel.reportConfigurationError("second")
        guard await eventually({ publications > 0 }), publications == 1 else {
            throw Failure("Settings did not receive the completed model update")
        }
        guard !catalog.selectedModel.windowVisible else { throw Failure("Settings requested the monitoring presentation") }
        catalog.setWindowSection(.monitoring)
        publications = 0
        let selectedModel = catalog.selectedModel
        let selectedUpdates = ChangeCount { _ = selectedModel.errorText }
        let rowUpdates = ChangeCount { _ = selectedModel.results }
        let trendUpdates = ChangeCount { _ = selectedModel.directoryTrend }
        catalog.selectedModel.reportConfigurationError("reopened")
        guard catalog.selectedModel.windowVisible, selectedUpdates.count == 1 else {
            throw Failure("Reopened monitoring window missed a model update")
        }
        guard let background = catalog.model(for: backgroundID), backgroundID != catalog.selectedID else {
            throw Failure("Missing second location for presentation test")
        }
        var statusUpdates = 0
        let status = catalog.statusItemUpdates.sink { statusUpdates += 1 }
        defer { status.cancel() }
        publications = 0
        background.reportConfigurationError("background only")
        guard await eventually({ statusUpdates > 0 }), selectedUpdates.count == 1, publications == 0 else {
            throw Failure("Background location refreshed the folder window or missed the menu bar")
        }
        statusUpdates = 0
        background.reportConfigurationError("background first")
        catalog.selectedModel.reportConfigurationError("selected next")
        guard await eventually({ statusUpdates > 0 }), selectedUpdates.count == 2, publications == 0 else {
            throw Failure("Selected folder updates were lost or sent through the catalog twice")
        }
        guard rowUpdates.count == 0, trendUpdates.count == 0 else {
            throw Failure("A status-only update invalidated directory rows or trend data")
        }
        catalog.setWindowSection(.settings)
        publications = 0
        background.reportConfigurationError("background settings")
        guard await eventually({ publications > 0 }) else {
            throw Failure("Settings missed a background model update")
        }
        catalog.setWindowSection(.monitoring)
    }

    private func verifyLiveDiagnostics(catalog: MonitoringCatalog, settingsURL: URL) async throws {
        let endpoint = try LiveDiagnostics.endpoint(for: settingsURL)
        defer {
            catalog.setLiveDiagnosticsEnabled(false)
            try? FileManager.default.removeItem(at: endpoint.appendingPathExtension("lock"))
        }
        func send(_ op: String, enabled: Bool? = nil) async throws -> [String: Any] {
            let data = try await Task.detached {
                try LiveDiagnostics.request(LiveDiagnosticsRequest(op: op, enabled: enabled), at: endpoint)
            }.value
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw Failure("Invalid live diagnostics response")
            }
            return object
        }
        guard !catalog.liveDiagnosticsEnabled, (try? await send("status")) == nil else {
            throw Failure("Live diagnostics must start disabled")
        }
        catalog.setLiveDiagnosticsEnabled(true)
        let initial = try await send("status")
        guard initial["ok"] as? Bool == true, let result = initial["result"] as? [String: Any],
              result["pid"] as? Int32 == getpid(),
              let locations = result["locations"] as? [[String: Any]],
              let selected = locations.first(where: { $0["id"] as? String == catalog.selectedID.uuidString }),
              let sample = selected["sample"] as? [String: Any],
              sample["historyPollMaximumSeconds"] as? Double == 3,
              sample["sampleAgeSeconds"] as? Double != nil else {
            throw Failure("Live diagnostics did not report the running monitor and its cached state")
        }
        guard try await send("restart")["ok"] as? Bool == false,
              try await send("setRecording")["ok"] as? Bool == false,
              !catalog.diagnosticsEnabled,
              try await send("setRecording", enabled: true)["ok"] as? Bool == true,
              catalog.diagnosticsEnabled else {
            throw Failure("Live diagnostics command scope or recording control failed")
        }
        catalog.setLiveDiagnosticsEnabled(false)
        guard !FileManager.default.fileExists(atPath: endpoint.path), (try? await send("status")) == nil else {
            throw Failure("Disabling live diagnostics left a reachable listener")
        }
    }
}
