import os
import XCTest
@testable import SpaceHelperApp
@testable import SpaceHelperCore
@testable import SpaceHelperEngine
import SpaceHelperProtocol

/// Locations that use the index and history of a folder above them.
@MainActor
final class SharedDataTests: DiskImageTestCase {
    private var state: URL { settings.deletingLastPathComponent() }
    private var home: String { base.path + "/home" }
    private var work: String { home + "/work" }

    override func setUp() async throws {
        try await super.setUp()
        for (name, bytes) in [("home/other", 50_000), ("home/work/first", 200_000), ("home/work/build/out", 100_000)] { try write(name, bytes) }
    }

    private func write(_ name: String, _ bytes: Int) throws { try write(name, bytes: bytes, on: "") }

    // MARK: - Decisions

    private func location(_ path: String, uuid: String? = nil, root: String? = nil, skipping: [String] = [], enabled: Bool = true) -> MonitorLocation {
        MonitorLocation(id: UUID(), path: path, kind: .customDirectory, isEnabled: enabled, excludedPaths: skipping, volumeUUID: uuid, volumeRoot: root)
    }

    private func choose(_ path: String, uuid: String? = nil, root: String? = nil, among others: [MonitorLocation],
                        _ inclusion: DiskInclusion = .init(mounted: [.startup], datasets: [])) -> MonitorLocation {
        inclusion.choosingData(for: location(path, uuid: uuid, root: root), among: others, new: UUID())
    }

    func testDeepestDataThatCoversTheFolderIsChosen() {
        let all = location("/"), users = location("/Users")
        let chosen = choose("/Users/example/work", among: [all, users])
        XCTAssertEqual(chosen.storageID, users.storageID)
        XCTAssertEqual(chosen.dataPath, "/Users")
        XCTAssertFalse(chosen.ownsData)
        XCTAssertEqual(choose("/Library", among: [all, users]).storageID, all.storageID)
        XCTAssertTrue(choose("/Users2", among: [users]).ownsData)

        // A skipped path around or inside the folder means that the data does not cover it.
        for skipped in ["/Users/example/work/build", "/Users/example", "/Users/example/work"] {
            let partial = location("/Users", skipping: [skipped])
            XCTAssertTrue(choose("/Users/example/work", among: [partial]).ownsData, skipped)
            XCTAssertEqual(choose("/Users/example/work", among: [all, partial]).storageID, all.storageID, skipped)
        }
        let beside = location("/Users", skipping: ["/Users/example/other"])
        XCTAssertEqual(choose("/Users/example/work", among: [beside]).excludedPaths, ["/Users/example/other"])
        XCTAssertTrue(choose("/Users/example/work", among: [location("/Users", enabled: false)]).ownsData, "Stopped data was started for a part of it")
        XCTAssertTrue(choose("/Volumes/A/x", uuid: "a", root: "/x", among: [all]).ownsData, "Another disk")
        // This only has the capacity of the disk.
        XCTAssertTrue(choose("/Users/example/work", among: [MountedDisk.startup.location]).ownsData)
    }

    func testDataOfTheSameFolderIsUsedAgain() {
        let stopped = location("/Users/example", skipping: ["/Users/example/x"], enabled: false)
        let again = choose("/Users/example", among: [stopped])
        XCTAssertEqual(again.storageID, stopped.storageID)
        XCTAssertEqual(again.excludedPaths, ["/Users/example/x"])
        let stored = DatasetRegistry.Dataset(id: UUID(), volumeUUID: "a", root: "/x", mountPath: "/Volumes/A", excludedPaths: ["/Volumes/A/x/y"], locationIDs: [])
        let inclusion = DiskInclusion(mounted: [], datasets: [stored])
        let moved = choose("/Volumes/A 1/x", uuid: "a", root: "/x", among: [], inclusion)
        XCTAssertEqual(moved.storageID, stored.id)
        XCTAssertEqual(moved.excludedPaths, ["/Volumes/A 1/x/y"])
        XCTAssertNotEqual(inclusion.choosingData(for: moved, among: [], new: UUID(), removing: [stored.id]).storageID, stored.id)
    }

    func testFolderOnAnIncludedDiskUsesTheDataOfTheDisk() throws {
        let disk = MountedDisk(path: "/Volumes/A", name: "A", volumeUUID: "a")
        var all = location("/")
        all.monitoredDisks = ["a"]
        let inclusion = DiskInclusion(mounted: [.startup, disk], datasets: [])
        let included = try XCTUnwrap(inclusion.locations(for: [all]).first)
        let photos = choose("/Volumes/A/photos", uuid: "a", root: "/photos", among: [all], inclusion)
        XCTAssertEqual(photos.storageID, included.storageID)
        XCTAssertEqual(photos.dataPath, "/Volumes/A")
        // A folder alone must not create a new whole-volume writer.
        XCTAssertTrue(inclusion.users(ofDataLeftBy: all.id, among: [all, photos]).isEmpty)
        XCTAssertTrue(inclusion.locations(for: [photos]).isEmpty)
        let scoped = inclusion.limitingWholeDiskShares([photos], removing: [])
        XCTAssertEqual(scoped.first?.dataPath, photos.path)
        XCTAssertNotEqual(scoped.first?.storageID, included.storageID)
        var stopped = photos
        stopped.isEnabled = false
        XCTAssertTrue(inclusion.locations(for: [stopped]).isEmpty)
        // The skipped paths of the disk are changed from any of its locations.
        var changed = [all, photos], next = inclusion
        next.rules = inclusion.changeSkippedPaths(of: photos, to: ["/Volumes/A/photos/raw"], locations: &changed)
        XCTAssertEqual(next.rules, ["a": ["/photos/raw"]])
        changed = next.settled(changed, source: photos.id)
        XCTAssertEqual(changed[1].storageID, photos.storageID)
        XCTAssertEqual(next.skippedPaths(of: all, among: changed), ["/Volumes/A/photos/raw"])
        next.rules = next.changeSkippedPaths(of: all, to: ["/Volumes/A/photos"], locations: &changed)
        XCTAssertTrue(next.settled(changed)[1].ownsData)
    }

    func testNestedLocationsAreSeparatedTogether() {
        let all = location("/"), inclusion = DiskInclusion(mounted: [.startup], datasets: [])
        var locations = [all]
        for path in ["/Users/example/work", "/Users/example"] { locations.append(choose(path, among: [all])) }
        let result = inclusion.separated(Array(locations.dropFirst()), in: locations)
        XCTAssertTrue(result[2].ownsData)
        XCTAssertEqual(result[1].storageID, result[2].storageID)
        XCTAssertFalse(result.dropFirst().contains { $0.storageID == all.storageID })
    }

    func testLinkedFolderHasNoPartOfTheData() throws {
        let link = base.path + "/home/link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: base.path + "/home/work")
        let catalog = catalog()
        defer { catalog.prepareForTermination() }
        try catalog.addLocation(path: home)
        try catalog.addLocation(path: link)
        XCTAssertEqual(catalog.fileLocations.map(\.ownsData), [true, true])
    }

    // MARK: - Monitoring

    private func add(_ catalog: MonitoringCatalog, _ path: String) throws -> MonitorLocation {
        let id = try catalog.addLocation(path: path)
        return try XCTUnwrap(catalog.fileLocations.first { $0.id == id })
    }

    private func current(_ catalog: MonitoringCatalog, _ location: MonitorLocation) throws -> MonitorLocation {
        try XCTUnwrap(catalog.fileLocations.first { $0.id == location.id })
    }

    private func assertRuns(_ catalog: MonitoringCatalog, _ location: MonitorLocation, change: Int64? = nil, _ message: String = "", line: UInt = #line) async throws {
        let expected = try totals(at: location.path)
        // Only the location on screen updates its change.
        if change != nil { catalog.model(for: location.id)?.setWindowVisible(true) }
        let ready = await eventually(20) {
            guard let model = catalog.model(for: location.id) else { return false }
            return model.canStopMonitoring && model.totals.allocatedSize == expected?.allocatedSize && model.totals.fileCount == expected?.fileCount
                && (change == nil || model.intervalChangeBytes >= change!)
        }
        let model = catalog.model(for: location.id)
        XCTAssertTrue(ready, "\(message) \(model?.statusText ?? "") \(model?.errorMessage ?? "") \(String(describing: model?.totals)) \(model?.intervalChangeBytes ?? -1)", line: line)
    }

    /// The models that hold a session for writing.
    private func writers(_ catalog: MonitoringCatalog) -> [IndexViewModel] {
        catalog.monitoredLocations.compactMap { catalog.model(for: $0.id) }.filter { $0.maintenance != nil }
    }

    private func files(_ dataset: UUID) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: state.path + "/locations")) ?? []).filter { $0.hasPrefix(dataset.uuidString) }
    }

    /// Both locations run, and a change in the inner one is recorded.
    private func monitored() async throws -> (catalog: MonitoringCatalog, outer: MonitorLocation, inner: MonitorLocation) {
        let catalog = catalog()
        let outer = try add(catalog, home)
        let monitoring = await catalog.startFolderMonitoring()
        XCTAssertTrue(monitoring)
        catalog.model(for: outer.id)?.changeInterval = .hour
        try await assertRuns(catalog, outer)
        try write("home/work/change", 300_000)
        try await assertRuns(catalog, outer, change: 300_000)
        let inner = try add(catalog, work)
        catalog.model(for: inner.id)?.changeInterval = .hour
        return (catalog, outer, inner)
    }

    func testInnerLocationShowsWhatTheOuterOneRecorded() async throws {
        let (catalog, outer, inner) = try await monitored()
        XCTAssertEqual(inner.storageID, outer.storageID)
        try await assertRuns(catalog, inner, change: 300_000)
        XCTAssertEqual(writers(catalog).count, 1)
        XCTAssertEqual(catalog.locations(sharingDataWith: inner).map(\.id), [outer.id, inner.id])

        let own = IndexViewModel(snapshotURL: base.appendingPathComponent("own.shidx"))
        own.rootPath = work
        own.startMonitoring()
        await own.waitForContent()
        let outside = try XCTUnwrap(catalog.model(for: outer.id)), model = try XCTUnwrap(catalog.model(for: inner.id))
        outside.setWindowVisible(true)
        outside.openDirectory(work)
        let same = await eventually(15) {
            outside.currentDirectoryPath == work && outside.results == model.results && !model.results.isEmpty
                && outside.intervalChangeBytes == model.intervalChangeBytes && outside.directoryChanges == model.directoryChanges
                && outside.currentDirectoryTotals == model.totals
        }
        XCTAssertTrue(same)
        XCTAssertEqual(own.results.map(\.id), model.results.map(\.id))
        XCTAssertEqual(own.totals, model.totals)

        // The folder of the location is the top one.
        model.goToParent()
        XCTAssertEqual(model.currentDirectoryPath, work)
        model.openDirectory(home)
        XCTAssertEqual(model.currentDirectoryPath, work)
        for name in ["other", "out"] {
            for searching in [model, own] {
                searching.query = name
                searching.refresh()
            }
            let found = await eventually(10) { !model.isLoading && !own.isLoading && own.results.map(\.id) == model.results.map(\.id) }
            XCTAssertTrue(found, "\(name) \(model.results.map(\.id)) \(own.results.map(\.id))")
        }
        XCTAssertEqual(model.results.map(\.id), [work + "/build/out"])
        own.prepareForTermination()

        catalog.clearHistory(of: inner)
        let cleared = await eventually(10) { outside.intervalChangeBytes == 0 && model.intervalChangeBytes == 0 }
        XCTAssertTrue(cleared)
        try await close(catalog)
    }

    func testRemovingTwoLocationsWaitsForTheOriginalWriter() async throws {
        let (catalog, outer, inner) = try await monitored()
        let remaining = try add(catalog, work + "/build")
        try await assertRuns(catalog, inner)
        try await assertRuns(catalog, remaining)
        let writer = try XCTUnwrap(catalog.model(for: outer.id))
        let reader = try XCTUnwrap(catalog.model(for: inner.id))
        let gate = DispatchSemaphore(value: 0)
        writer.historyQueue.async { _ = gate.wait(timeout: .now() + 10) }
        defer { gate.signal() }
        try catalog.removeLocation(outer.id)
        try catalog.removeLocation(inner.id)
        let settled = await eventually(3) { !reader.isStopping }
        XCTAssertTrue(settled)
        let next = try XCTUnwrap(catalog.dataOwner(of: remaining))
        let replacement = try XCTUnwrap(catalog.model(for: next.id))
        let premature = await eventually(0.3) { replacement.isStarting || replacement.isMonitoring || replacement.errorMessage != nil }
        XCTAssertTrue(writer.isStopping)
        XCTAssertFalse(premature)
        gate.signal()
        let transferred = await eventually(15) { replacement.canStopMonitoring && self.writers(catalog).count == 1 }
        XCTAssertTrue(transferred, replacement.errorMessage ?? replacement.statusText)
        // A retained page alone would also look ready. Verify a fresh event through the new owner.
        try write("home/work/build/after", 120_000)
        try await assertRuns(catalog, remaining, change: 120_000)
        XCTAssertEqual(writers(catalog).count, 1)
        try await close(catalog)
    }

    func testQuitWaitsForRemovedWriterAndRetriesItsSave() async throws {
        let (catalog, outer, inner) = try await monitored()
        try await assertRuns(catalog, inner, change: 300_000)
        let writer = try XCTUnwrap(catalog.model(for: outer.id))
        let manager = FileManager.default
        let journal = state.appendingPathComponent("locations/\(outer.storageID.uuidString).calibration.json")
        if manager.fileExists(atPath: journal.path) { try manager.removeItem(at: journal) }
        try manager.createDirectory(at: journal, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: journal.appendingPathComponent("item"))
        try catalog.removeLocation(outer.id)
        XCTAssertNil(catalog.model(for: outer.id))
        XCTAssertTrue(writer.isStopping)
        // The removed writer is already outside the visible models.
        let work = catalog.beginTermination()
        var failures = 0
        for save in work {
            do { try await save() }
            catch {
                failures += 1
                try manager.removeItem(at: journal)
                try await save()
            }
        }
        XCTAssertEqual(failures, 1)
        XCTAssertTrue(manager.fileExists(atPath: journal.path))
        let reopened = self.catalog()
        let started = await reopened.startFolderMonitoring()
        XCTAssertTrue(started)
        try await assertRuns(reopened, inner, change: 300_000)
        try await close(reopened)
    }

    func testLastLocationCannotDeleteFilesWhileTheOriginalWriterIsClosing() async throws {
        let (catalog, outer, inner) = try await monitored()
        try await assertRuns(catalog, inner)
        let writer = try XCTUnwrap(catalog.model(for: outer.id))
        let saved = await eventually(10) { self.files(outer.storageID).contains(outer.storageID.uuidString + ".shidx") }
        XCTAssertTrue(saved)
        let gate = DispatchSemaphore(value: 0)
        writer.historyQueue.async { _ = gate.wait(timeout: .now() + 10) }
        defer { gate.signal() }
        try catalog.removeLocation(outer.id)
        try catalog.removeLocation(inner.id)
        let lost = await eventually(0.5) { !self.files(outer.storageID).contains(outer.storageID.uuidString + ".shidx") }
        XCTAssertTrue(writer.isStopping)
        XCTAssertFalse(lost)
        gate.signal()
        let removed = await eventually(15) { !writer.isStopping && self.files(outer.storageID).isEmpty }
        XCTAssertTrue(removed, "\(files(outer.storageID))")
        try await close(catalog)
    }

    func testStoppedInnerLocationShowsItsPart() async throws {
        let (catalog, outer, inner) = try await monitored()
        try await assertRuns(catalog, inner, change: 300_000)
        let expected = try XCTUnwrap(totals(at: work))
        let writer = try XCTUnwrap(catalog.model(for: outer.id))
        let gate = DispatchSemaphore(value: 0)
        writer.historyQueue.async { _ = gate.wait(timeout: .now() + 10) }
        defer { gate.signal() }
        catalog.stopFolderMonitoring()
        let model = try XCTUnwrap(catalog.model(for: inner.id))
        let premature = await eventually(0.3) { !model.isStopping }
        XCTAssertTrue(writer.isStopping)
        XCTAssertFalse(premature, "Opened the shared snapshot before the writer finished saving")
        gate.signal()
        let shown = await eventually(15) {
            !model.isMonitoring && !model.isStopping && model.totals.allocatedSize == expected.allocatedSize && model.intervalChangeBytes >= 300_000
        }
        XCTAssertTrue(shown, "\(model.statusText) \(model.totals) \(model.intervalChangeBytes)")
        model.query = "other"
        model.refresh()
        let bounded = await eventually(10) { !model.isLoading && model.results.isEmpty }
        XCTAssertTrue(bounded)
        try await close(catalog)

        let reopened = self.catalog()
        XCTAssertEqual(try current(reopened, inner).dataPath, home)
        let monitoring = await reopened.startFolderMonitoring()
        XCTAssertTrue(monitoring)
        try await assertRuns(reopened, inner, change: 300_000)
        XCTAssertEqual(writers(reopened).count, 1)
        // Disabled and enabled again, it still uses the same data.
        reopened.setLocationEnabled(false, id: inner.id)
        reopened.setLocationEnabled(true, id: inner.id)
        XCTAssertEqual(try current(reopened, inner).storageID, outer.storageID)
        try await assertRuns(reopened, inner, change: 300_000)
        try await close(reopened)
    }

    func testOuterLocationAddedLaterGetsItsOwnData() async throws {
        let catalog = catalog()
        let inner = try add(catalog, work), outer = try add(catalog, home)
        XCTAssertNotEqual(inner.storageID, outer.storageID)
        XCTAssertTrue(try current(catalog, inner).ownsData)
        let monitoring = await catalog.startFolderMonitoring()
        XCTAssertTrue(monitoring)
        try await assertRuns(catalog, inner)
        try await assertRuns(catalog, outer)
        XCTAssertEqual(writers(catalog).count, 2)
        try await close(catalog)
    }

    func testRemovalMustBeConfirmedAgainIfTheSharedIndexWouldNowBeDeleted() throws {
        let catalog = catalog()
        defer { catalog.prepareForTermination() }
        let outer = try add(catalog, home)
        let inner = try add(catalog, work)
        let confirmation = catalog.removal(of: inner)
        XCTAssertTrue(confirmation.standard.keepsIndex)
        try catalog.removeLocation(outer.id)
        XCTAssertFalse(catalog.removal(of: inner).standard.keepsIndex)
        XCTAssertThrowsError(try catalog.removeLocation(confirmation)) { error in
            XCTAssertEqual(error as? MonitorLocationError, .removalChanged)
        }
        XCTAssertEqual(catalog.fileLocations.map(\.id), [inner.id])
        XCTAssertEqual(try current(catalog, inner).storageID, outer.storageID)
    }

    func testDataIsKeptForTheInnerLocation() async throws {
        for removes in [true, false] {
            let (catalog, outer, inner) = try await monitored()
            XCTAssertEqual(catalog.locations(usingDataOf: outer).map(\.id), [inner.id])
            XCTAssertEqual(catalog.locations(usingDataOf: inner), [])
            if removes { try catalog.removeLocation(catalog.removal(of: outer)) }
            else { catalog.setLocationEnabled(false, id: outer.id) }
            XCTAssertEqual(catalog.includedLocations.map(\.path), [home])
            try await assertRuns(catalog, inner, change: 300_000, "removes \(removes)")
            XCTAssertEqual(writers(catalog).count, 1)
            try await close(catalog)

            let reopened = self.catalog()
            let monitoring = await reopened.startFolderMonitoring()
            XCTAssertTrue(monitoring)
            try await assertRuns(reopened, inner, change: 300_000, "reopened, removes \(removes)")
            // The files go with the last location that uses them.
            XCTAssertFalse(files(outer.storageID).isEmpty)
            if !removes { try reopened.removeLocation(outer.id) }
            XCTAssertFalse(files(outer.storageID).isEmpty)
            try reopened.removeLocation(inner.id)
            let deleted = await eventually(15) { self.files(outer.storageID).isEmpty }
            XCTAssertTrue(deleted, "\(files(outer.storageID))")
            XCTAssertTrue(reopened.includedLocations.isEmpty)
            try await close(reopened)
            try FileManager.default.removeItem(at: state)
            try FileManager.default.removeItem(atPath: work + "/change")
        }
    }

    func testInnerLocationStartsAnewWhenTheDataIsStopped() async throws {
        for removes in [true, false] {
            let (catalog, outer, inner) = try await monitored()
            try await assertRuns(catalog, inner)
            if removes { try catalog.removeLocation(catalog.removal(of: outer), keepsData: false) }
            else { catalog.setLocationEnabled(false, id: outer.id, keepsData: false) }
            let separate = try current(catalog, inner)
            XCTAssertTrue(separate.ownsData)
            XCTAssertNotEqual(separate.storageID, outer.storageID)
            XCTAssertTrue(catalog.includedLocations.isEmpty)
            try await assertRuns(catalog, separate, "removes \(removes)")
            XCTAssertLessThan(try XCTUnwrap(catalog.model(for: inner.id)).intervalChangeBytes, 300_000)
            let settled = await eventually(15) { self.files(outer.storageID).isEmpty == removes }
            XCTAssertTrue(settled)
            if !removes {
                catalog.setLocationEnabled(true, id: outer.id)
                try await assertRuns(catalog, outer, change: 300_000)
                XCTAssertEqual(try current(catalog, inner).storageID, separate.storageID)
            }
            try await close(catalog)
            try FileManager.default.removeItem(at: state)
            try FileManager.default.removeItem(atPath: work + "/change")
        }
    }

    func testSkippedPathsBelongToTheWholeData() async throws {
        let (catalog, outer, inner) = try await monitored()
        try await assertRuns(catalog, inner, change: 300_000)
        // From the inner location: it keeps the data, which skips the folder for both.
        let build = work + "/build"
        XCTAssertEqual(Set(catalog.locationsCleared(byExcluding: [build], of: inner).map(\.id)), [outer.id, inner.id])
        XCTAssertEqual(catalog.locationsSeparated(byExcluding: [build], of: inner), [])
        catalog.setExcludedPaths([build], id: inner.id)
        for location in [outer, inner] {
            XCTAssertEqual(catalog.skippedPaths(of: try current(catalog, location)), [build])
            XCTAssertEqual(try current(catalog, location).storageID, outer.storageID)
            let expected = try XCTUnwrap(totals(at: location.path)).fileCount - 1
            let applied = await eventually(20) {
                guard let model = catalog.model(for: location.id) else { return false }
                return model.canStopMonitoring && model.totals.fileCount == expected
            }
            XCTAssertTrue(applied, "\(location.path) \(String(describing: catalog.model(for: location.id)?.totals))")
        }
        XCTAssertEqual(writers(catalog).count, 1)

        // From the outer one: the inner one can no longer share.
        XCTAssertEqual(catalog.locationsSeparated(byExcluding: [work], of: outer).map(\.id), [inner.id])
        XCTAssertEqual(catalog.locationsCleared(byExcluding: [work], of: outer).map(\.id), [outer.id])
        catalog.setExcludedPaths([work], id: outer.id)
        let separate = try current(catalog, inner)
        XCTAssertTrue(separate.ownsData)
        XCTAssertEqual(separate.excludedPaths, [])
        try await assertRuns(catalog, separate)
        // The inner scan can finish while the outer writer is still saving and rechecking access.
        let parent = try XCTUnwrap(catalog.model(for: outer.id))
        let scan = try DirectoryScanner(excludedPaths: [work]).scan(root: home)
        let expected = try XCTUnwrap(IndexStore(rootPath: home, records: scan.records).totals(at: home))
        let restarted = await eventually(20) { parent.canStopMonitoring && parent.totals == expected }
        XCTAssertTrue(restarted, parent.errorMessage ?? parent.statusText)
        XCTAssertEqual(writers(catalog).count, 2)
        // A folder that is skipped gets data of its own.
        XCTAssertEqual(try add(catalog, build).storageID, separate.storageID)
        try await close(catalog)
    }

    func testFolderAddedAgainAfterItsRemovalIsNew() async throws {
        let (catalog, outer, inner) = try await monitored()
        try catalog.removeLocation(inner.id)
        XCTAssertFalse(files(outer.storageID).isEmpty)
        try catalog.removeLocation(outer.id)
        let again = try add(catalog, home)
        XCTAssertNotEqual(again.storageID, outer.storageID)
        let monitoring = await catalog.startFolderMonitoring()
        XCTAssertTrue(monitoring)
        try await assertRuns(catalog, again)
        let deleted = await eventually(15) { self.files(outer.storageID).isEmpty }
        XCTAssertTrue(deleted)
        XCTAssertLessThan(try XCTUnwrap(catalog.model(for: again.id)).intervalChangeBytes, 300_000)
        try await close(catalog)
    }

    func testDowngradeFindsTheSharedDataAgain() throws {
        let first = catalog()
        let outer = try add(first, home), inner = try add(first, work)
        first.prepareForTermination()
        var stored = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any])
        var locations = try XCTUnwrap(stored["locations"] as? [[String: Any]])
        for index in locations.indices { for key in ["datasetID", "dataRoot", "volumeRoot"] { locations[index][key] = nil } }
        stored["locations"] = locations
        try JSONSerialization.data(withJSONObject: stored).write(to: settings)
        let second = catalog()
        defer { second.prepareForTermination() }
        XCTAssertEqual(try current(second, inner).storageID, outer.storageID)
        XCTAssertEqual(try current(second, inner).dataPath, home)
        XCTAssertTrue(try current(second, outer).ownsData)
    }

    // MARK: - Service

    func testServiceSharesTheDataAndPassesItOn() async throws {
        let (catalog, outer, inner) = try await monitored()
        try await assertRuns(catalog, inner, change: 300_000)
        try await close(catalog)
        let host = DailyHost(settingsURL: settings, recheckDelay: .milliseconds(5),
                             probe: { DiskAccessSettings.read(paths: ["/fixture.db"]) { _ in 0 } }, mountedDisks: { [.startup] })
        func page(_ location: MonitorLocation, _ request: (inout DailyRequest) -> Void = { _ in }) async -> DailyResponse? {
            await host.tick()
            var value = DailyRequest(op: .page, id: location.id, interval: 3600)
            request(&value)
            return try? await host.handle(value)
        }
        func assertServed(_ message: String) async throws {
            let expected = try totals(at: work)
            let served = await eventually(20) {
                guard let page = await page(inner), !page.warming else { return false }
                return page.root == work && page.rootTotals?.allocatedSize == expected?.allocatedSize && page.history?.net ?? 0 >= 300_000
            }
            XCTAssertTrue(served, message)
        }
        try await assertServed("both")
        let search = await page(inner) { $0.search = "other" }
        XCTAssertEqual(search?.rows?.count, 0)
        let above = await page(inner) { $0.directory = home }
        XCTAssertNil(above)
        let both = await page(outer)
        XCTAssertEqual(both?.session, search?.session, "Two sessions for the same data")

        // The window removes the outer location while the service runs.
        var stored = try JSONDecoder().decode(StoredMonitoringSettings.self, from: Data(contentsOf: settings))
        stored.locations.removeAll { $0.id == outer.id }
        try JSONEncoder().encode(stored).write(to: settings)
        try await assertServed("kept")
        _ = try await host.handle(.init(op: .drain))

        let back = self.catalog()
        let monitoring = await back.startFolderMonitoring()
        XCTAssertTrue(monitoring)
        try await assertRuns(back, inner, change: 300_000)
        try await close(back)
    }
}
