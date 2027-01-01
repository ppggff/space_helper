// Only added to a scratch QA build with a unique bundle ID and generated data paths.
import Foundation
import ServiceManagement
import SpaceHelperCore
import SpaceHelperProtocol

@MainActor enum DailySmoke {
    static let deniedPath = qaRoot + "/second/denied"

    // Only this disposable binary accepts the fixture image. Production disk
    // discovery must not depend on the developer's attached devices during QA.
    nonisolated static func mounts() -> [MountedDisk] {
        let path = qaRoot + "/first/external"
        var root = stat(), disk = stat()
        guard stat(qaRoot, &root) == 0, stat(path, &disk) == 0, root.st_dev != disk.st_dev,
              let uuid = RootIdentity.read(path)?.volumeUUID else { return [.startup] }
        return [.startup, MountedDisk(path: path, name: "External", volumeUUID: uuid.uuidString)]
    }

    static func check(_ ok: Bool, _ name: String) throws {
        guard ok else { throw DailyFailure(message: name) }
    }

    static func wait(_ name: String, _ done: () -> Bool) async throws {
        let start = Date()
        while !done() {
            if Date().timeIntervalSince(start) > 24 { throw DailyFailure(message: "Timed out: " + name) }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    static func run(_ action: String, settings: URL) async throws {
        guard DailyConnection.client.hasPrefix("com.spacehelper.DailyQA."),
              settings.path.hasPrefix(qaRoot + "/") else { throw DailyFailure(message: "QA isolation") }
        let agent = DailyConnection.agent
        if action == "clean" {
            if agent.status == .enabled || agent.status == .requiresApproval { try await agent.unregister() }
            UserDefaults.standard.removePersistentDomain(forName: DailyConnection.client)
            return
        }
        let root = qaRoot + "/first"
        if action != "seed" && action != "local" {
            UserDefaults.standard.set(true, forKey: DailyConnection.preference)
            await DailyConnection.connectIfRequested()
            try check(DailyConnection.connected, "service: " + (DailyConnection.launchNote ?? "?"))
            try check(try ApplicationDataLock.acquire(in: settings.deletingLastPathComponent()) == nil, "exclusive writer")
        }
        if action == "external" || action == "disconnected" {
            let registry = try DatasetRegistry.load(from: DatasetRegistry.url(settings: settings))
            guard let dataset = registry.datasets.first(where: { $0.mountPath == root + "/external" && $0.root == "/" }),
                  let id = dataset.locationIDs.first else { throw DailyFailure(message: "missing disk dataset") }
            _ = try await DailyConnection.send(.init(op: .synchronize))
            if action == "external" {
                let disk = try await DailyConnection.send(.init(op: .page, id: id, directory: dataset.mountPath))
                try check(!disk.warming && disk.rows?.contains { $0.id == dataset.mountPath + "/proof.dat" } == true,
                          "file missing from external disk")
            } else {
                do {
                    _ = try await DailyConnection.send(.init(op: .page, id: id))
                    throw DailyFailure(message: "disconnected disk still has an open writer")
                } catch let failure as DailyFailure where failure.message.contains("未启用此位置") {}
            }
            let options = try JSONDecoder().decode(StoredMonitoringSettings.self, from: Data(contentsOf: settings))
            guard let folder = options.locations.first(where: { $0.path == root }) else { throw ServiceFailure.invalid }
            let page = try await DailyConnection.send(.init(op: .page, id: folder.id, directory: root))
            try check(page.rootTotals?.fileCount == 3, "parent counted another disk's files")
            print("DAILY PASS", action)
            return
        }
        if action == "retry" {
            let options = try JSONDecoder().decode(StoredMonitoringSettings.self, from: Data(contentsOf: settings))
            guard let location = options.locations.first(where: { $0.path == qaRoot + "/retry" }) else {
                throw DailyFailure(message: "missing retry fixture")
            }
            let initial = try await DailyConnection.send(.init(op: .synchronize))
            var sawFailure = false
            for _ in 0..<60 {
                do { _ = try await DailyConnection.send(.init(op: .page, id: location.id)) }
                catch let failure as DailyFailure where failure.message.contains("未启用此位置") {
                    sawFailure = true
                    break
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            try check(sawFailure, "missing fixture did not fail")
            try FileManager.default.createDirectory(atPath: location.path, withIntermediateDirectories: false)
            try Data([1]).write(to: URL(fileURLWithPath: location.path).appendingPathComponent("restored"))
            for _ in 0..<160 {
                if let page = try? await DailyConnection.send(.init(op: .page, id: location.id)),
                   page.rootTotals?.fileCount == 1 {
                    try check(page.process == initial.process, "retry replaced the agent")
                    print("DAILY PASS automatic retry")
                    return
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw DailyFailure(message: "location did not recover")
        }
        if action == "drain" {
            UserDefaults.standard.set(false, forKey: DailyConnection.preference)
            await DailyConnection.connectIfRequested()
            try check(agent.status != .enabled, "unregister")
            UserDefaults.standard.removePersistentDomain(forName: DailyConnection.client)
            return
        }
        if ["restricted", "growth", "partial", "incomplete", "disabled"].contains(action) {
            let options = try JSONDecoder().decode(StoredMonitoringSettings.self, from: Data(contentsOf: settings))
            guard let id = options.locations.first(where: { $0.path == qaRoot + "/second" })?.id else {
                throw DailyFailure(message: "missing restricted fixture")
            }
            _ = try await DailyConnection.send(.init(op: .synchronize))
            let partial = action == "partial"
            let enabled = action == "restricted" || action == "growth" || partial
            let files: Int64 = partial ? 2 : enabled ? 4 : 0
            let expectedSize: Int64 = partial ? 65536 : action == "growth" ? 196608 : enabled ? 131072 : 0
            for _ in 0..<80 {
                let page = try await DailyConnection.send(.init(op: .page, id: id, interval: 60))
                if page.rootTotals?.fileCount == files + 1,
                   page.rootTotals?.allocatedSize == 8192 + expectedSize {
                    let row = page.rows?.first(where: { $0.id == deniedPath })
                    if partial {
                        try check(page.supplements?.values.first?.partialGeneration == 1, "partial coverage")
                    }
                    if action == "incomplete" {
                        try check(page.restrictedFailures?.first { $0.key.path == deniedPath }?.value == .incomplete, "partial scan reason")
                    } else if action == "disabled" {
                        try check(page.restrictedFailures == nil, "disabled retains a failure")
                    }
                    let delta: Int64 = action == "restricted" ? 0 : 65536
                    try check((page.history?.sources["restricted"] ?? 0) == delta, "restricted source")
                    try check((page.history?.children[deniedPath] ?? 0) == delta, "restricted propagation")
                    if action == "growth" {
                        try check(page.history?.trend?.points.last?.netBytes == delta, "restricted trend")
                        try check((page.history?.rootRate ?? 0) > 0, "restricted rate")
                        let result = try await DailyConnection.send(.init(op: .rapid, id: id, directory: qaRoot + "/second",
                                                                          interval: 60, rapidMinimumMB: 0, rapidDirection: .growth))
                        try check(result.rapid?.changes[deniedPath] == delta &&
                                  result.rapid?.rows.first?.id == deniedPath &&
                                  result.rapid?.rows.first?.totals?.allocatedSize == expectedSize, "restricted rapid changes")
                    }
                    try check(page.supplements?.first { $0.key.path == deniedPath }?.value.files == (enabled ? files : nil), "restricted summary")
                    try check(row?.totals?.allocatedSize == expectedSize, "restricted row")
                    try check(page.uncovered.contains(deniedPath), "still restricted")
                    let search = try await DailyConnection.send(.init(op: .page, id: id, search: "denied"))
                    try check(search.rows?.first?.totals?.fileCount == files, "restricted search")
                    print("DAILY PASS", action)
                    return
                }
                try await Task.sleep(for: .milliseconds(200))
            }
            throw DailyFailure(message: "restricted totals timeout")
        }
        let catalog = MonitoringCatalog(settingsURL: settings, migrateLegacyDefaults: false, diskAccessProbe: { .granted },
                                        mountedDisks: mounts, allowsDiskImages: true)
        catalog.setWindowSection(.monitoring)
        if action == "seed" {
            let id = try catalog.addLocation(path: root)
            _ = try catalog.addLocation(path: qaRoot + "/second", selectAfterAdding: false)
            catalog.select(id)
            catalog.setExcludedPaths([root + "/ignored"], id: id)
            try check(await catalog.startFolderMonitoring(), "start")
        } else { catalog.restoreMonitoring() }
        let first = try requireModel(catalog, root)
        let second = try requireModel(catalog, qaRoot + "/second")
        let id = catalog.enabledFileLocations.first(where: { $0.path == root })!.id
        let expected: Int64 = action == "seed" || action == "attach" ? 2 : 3
        do {
            try await wait("initial contents") {
                first.isMonitoring && !first.isStarting && first.totals.fileCount == expected && second.totals.fileCount == 1
            }
        } catch {
            let phase = first.isStarting ? "starting" : first.isMonitoring ? "running" : "idle"
            throw DailyFailure(message: "Initial contents timeout (\(action), \(phase)): first=\(first.totals.fileCount)/\(expected), second=\(second.totals.fileCount)/1")
        }
        try check(first.results.count == Int(expected) && !first.results.contains { $0.id.hasSuffix("ignored") }, "exclusions")
        if DailyConnection.connected {
            let report = try await DailyConnection.send(.init(op: .page, id: id, directory: root, interval: 3600))
            try check(report.status?.mappedByteCount ?? 0 > 0, "daily checkpoint not reused")
            print("DAILY SESSION", report.process, report.session!.uuidString)
        }
        let initialRows = first.results
        first.openDirectory(root + "/folder")
        if DailyConnection.connected {
            try check(first.currentDirectoryPath == root && first.results == initialRows && first.hasDirectoryContents,
                      "blank or mislabeled page before remote navigation completed")
        }
        try await wait("browse") { !first.isLoading && first.results.count == 1 }
        try check(first.currentDirectoryPath == root + "/folder", "wrong path after navigation")
        if DailyConnection.connected {
            first.goBack()
            try check(first.results.count == 1 && first.currentDirectoryPath == root + "/folder", "back flashed blank")
            try await wait("back from remote page") { !first.isLoading && first.currentDirectoryPath == root }
            first.goForward()
            try await wait("forward to remote page") { !first.isLoading && first.currentDirectoryPath == root + "/folder" }
            print("DAILY PASS atomic remote navigation")
        }
        first.query = "needle"
        first.searchScope = .directory
        first.refresh()
        try await wait("search") { !first.isLoading && first.results.first?.id.hasSuffix("needle.txt") == true }
        try check(first.results[0].displayAllocatedSize > 0, "search allocation")
        first.query = ""
        first.goToParent()
        try await wait("back") { !first.isLoading && first.currentDirectoryPath == root }
        let paths = await first.activityPaths([root + "/folder/needle.txt"], includeHistory: true)
        try check(paths.count == 1, "path details")
        if action == "verify" || action == "local" {
            let branch = root + "/folder/" + action
            let leaf = branch + "/leaf"
            try FileManager.default.createDirectory(atPath: leaf, withIntermediateDirectories: true)
            try Data(repeating: 1, count: 32768).write(to: URL(fileURLWithPath: leaf + "/file"))
            try await wait("deep change") { first.totals.fileCount == expected + 1 }
            let rapid = try await first.queries.rapidPage(directory: root, interval: 60, threshold: RapidChangeThreshold(rawValue: 0)!,
                                                  direction: .growth, depth: .smart)
            // The remote fixture also added while-closed.txt directly at the root.
            let expectedRows: Set<String> = action == "verify" ? [root, leaf] : [leaf]
            try check(Set(rapid.rows.map(\.id)) == expectedRows && rapid.rows.count == expectedRows.count &&
                      (rapid.changes[leaf] ?? 0) > 0 && (action != "verify" || (rapid.changes[root] ?? 0) > 0),
                      "containing folders only")
            guard let leafRow = rapid.rows.first(where: { $0.id == leaf }) else { throw DailyFailure(message: "missing leaf") }
            first.select(leafRow.metadata)
            try await wait("rapid navigation") { first.currentDirectoryPath == leaf && !first.isLoading }
            let nested = try await first.queries.rapidPage(directory: first.currentDirectoryPath, interval: 60,
                                                   threshold: RapidChangeThreshold(rawValue: 0)!, direction: .growth, depth: .smart)
            try check(nested.rows.map(\.id) == [leaf] && nested.changes[leaf] == rapid.changes[leaf], "rapid folder scope")
            try check(first.directorySwipeDestination(.back, usingHistory: true) == root &&
                      first.directorySwipeDestination(.back) == branch, "rapid visit vs breadcrumb")
            first.followHistory(.back)
            try await wait("rapid back") { first.currentDirectoryPath == root && !first.isLoading }
            let large = try await first.queries.rapidPage(directory: root, interval: 60, threshold: .mb500, direction: .all, depth: .smart)
            try check(large.rows.isEmpty, "rapid threshold")
            let previousOrder = first.tableSortField
            let previousInterval = first.changeInterval
            let detour = RapidFileVisit(directory: root, interval: previousInterval, threshold: .mb500,
                                        direction: .growth, depth: .smart, sort: RapidChangeSort(),
                                        topRow: leaf, openedRow: branch)
            first.openRapidFiles(detour)
            if DailyConnection.connected {
                try check(first.currentDirectoryPath == root && first.rapidFileVisit == nil, "premature file list")
            }
            try await wait("file list") { first.currentDirectoryPath == branch && !first.isLoading }
            try check(first.rapidFileVisit?.directory == root && first.tableSortField == .change &&
                      !first.tableAscending && first.tableResults.first?.id == leaf, "temporary file order")
            first.openDirectory(leaf)
            try await wait("nested file list") { first.currentDirectoryPath == leaf && !first.isLoading }
            try check(first.directorySwipeDestination(.back) == branch && first.previousDirectoryPath == branch,
                      "detour changed ordinary navigation")
            first.changeInterval = previousInterval == .hour ? .day : .hour
            var restored: RapidFileVisit?
            first.returnToRapidChanges { restored = $0 }
            try await wait("return to rapid") { first.currentDirectoryPath == root && !first.isLoading }
            try check(restored?.topRow == leaf && first.rapidFileVisit == nil && first.changeInterval == previousInterval &&
                      first.tableSortField == previousOrder && first.previousDirectoryPath == leaf, "rapid return state")
            let same = RapidFileVisit(directory: root, interval: previousInterval, threshold: .mb500,
                                      direction: .all, depth: .smart, sort: RapidChangeSort(), topRow: nil, openedRow: root)
            first.openRapidFiles(same)
            try check(first.rapidFileVisit != nil && first.previousDirectoryPath == leaf, "current folder file list")
            first.returnToRapidChanges { _ in }
            try check(first.rapidFileVisit == nil && first.previousDirectoryPath == leaf, "current folder return")
            print("DAILY PASS rapid file list and return", action)
            try FileManager.default.removeItem(atPath: branch)
            try await wait("deep cleanup") { first.totals.fileCount == expected }
            print("DAILY PASS deepest", action)
        }
        if DailyConnection.connected {
            try await wait("service volume reports") { catalog.volumeHistory.reports[.minute] != nil }
            guard let latest = catalog.volumeHistory.reports[.minute]?.latest.date else {
                throw DailyFailure(message: "missing remote volume sample")
            }
            let marker = settings.deletingLastPathComponent().appendingPathComponent("sample-date")
            if action == "attach" {
                try JSONEncoder().encode(latest).write(to: marker)
            } else if action == "verify" {
                let earlier = try JSONDecoder().decode(Date.self, from: Data(contentsOf: marker))
                try check(latest > earlier, "no new sample while detached")
                let trend = await catalog.volumeHistory.trend(in: earlier...latest)
                try check((trend?.segments.flatMap { $0 }.count ?? 0) >= 2, "missing trend while detached")
                print("DAILY CAPACITY PASS")
            }
        }
        if action == "verify" {
            let history = await first.historyForBrowser(directory: root)
            try check((history?.rootSession ?? 0) > 0, "change while detached")
            try check(await first.queries.chartHistory(now: Date(), directory: first.currentDirectoryPath) != nil, "chart")
            try check(await first.indexedDirectoryTotals(at: root + "/folder")?.fileCount == 1, "indexed totals")
            try await verifyLargePage(first, id: id, root: root)
            first.calibrateCurrentDirectory()
            try await wait("calibration") { first.lastCalibrationDirectoryCount > 0 }
            catalog.stopFolderMonitoring()
            try await wait("saved results") { !first.isStopping && !second.isStopping && first.canBrowseIndex }
            try check(await catalog.startFolderMonitoring(), "restart")
            try await wait("restarted") { !first.isStarting && first.totals.fileCount == 3 && second.totals.fileCount == 1 }
        }
        for save in catalog.beginTermination() { try await save() }
        print("DAILY PASS", action)
    }

    private static func verifyLargePage(_ model: IndexViewModel, id: UUID, root: String) async throws {
        let cancelled = Task {
            try await DailyConnection.send(.init(op: .page, id: id, directory: root + "/cancel-test"))
        }
        try await wait("started read") { FileManager.default.fileExists(atPath: qaRoot + "/reading") }
        let companion = Task {
            try await DailyConnection.send(.init(op: .page, id: id, directory: root + "/peer-test"))
        }
        try await wait("started companion read") { FileManager.default.fileExists(atPath: qaRoot + "/peer-reading") }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            throw DailyFailure(message: "cancelled read unexpectedly returned")
        } catch is CancellationError {}
        try await wait("cancelled service read") { FileManager.default.fileExists(atPath: qaRoot + "/cancelled") }
        let companionReply = try await companion.value
        try check(companionReply.granted, "cancelled a different query on the shared connection")
        print("DAILY PASS cancelled one XPC read while a second read completed")
        let count = DailyDirectoryBatch.minimumCount
        let staged = qaRoot + "/staged"
        let target = root + "/wide"
        let fm = FileManager.default
        try fm.createDirectory(atPath: staged, withIntermediateDirectories: false)
        for i in 0..<count { try Data().write(to: URL(fileURLWithPath: staged + "/row-\(i)")) }
        try fm.moveItem(atPath: staged, toPath: target)
        try await wait("wide folder") { model.totals.fileCount == count + 3 }
        let countOnly = try await DailyConnection.send(.init(op: .directoryCount, id: id, directory: target))
        try check(countOnly.directEntryCount == count && countOnly.rows == nil && countOnly.directoryBatchV1 == nil,
                  "count-only request returned a listing or an incorrect count")
        let page = try await DailyConnection.send(.init(op: .page, id: id, directory: target))
        guard let token = page.directoryToken, page.rows?.count == count else { throw DailyFailure(message: "wide snapshot") }
        let extra = target + "/extra"
        try Data([1]).write(to: URL(fileURLWithPath: extra))
        try await wait("wide edit") { model.totals.fileCount == count + 4 }
        let request = DailyRequest(op: .page, id: id, directory: target, knownRevision: page.revision,
                                   knownSession: page.session, knownSupplements: page.supplements, directoryToken: token)
        let delta = try await DailyConnection.send(request)
        try check(delta.changedPaths == [extra] && delta.rows?.map(\.id) == [extra], "wide sparse edit")
        let stale = try await DailyConnection.send(request)
        try check(stale.changedPaths == nil && stale.rows?.count == count + 1, "expired token fallback")
        model.openDirectory(target)
        try await wait("wide navigation") { model.currentDirectoryPath == target && model.results.count == count + 1 }
        try fm.removeItem(atPath: extra)
        try await wait("wide removal") { model.results.count == count && !model.results.contains { $0.id == extra } }
        model.goBack()
        try await wait("wide back") { model.currentDirectoryPath == root && !model.isLoading }
        try fm.removeItem(atPath: target)
        try await wait("wide cleanup") { model.totals.fileCount == 3 }
        model.confirmLargeDirectory = { _, _ in false }
        defer { model.confirmLargeDirectory = nil }
        model.goForward()
        await model.waitForContent()
        try check(model.currentDirectoryPath == root && !model.canGoForward, "deleted history blocked forward")
        print("DAILY PASS wide page, sparse edit, fallback and deletion")
    }

    private static func requireModel(_ catalog: MonitoringCatalog, _ path: String) throws -> IndexViewModel {
        guard let location = catalog.enabledFileLocations.first(where: { $0.path == path }),
              let model = catalog.model(for: location.id) else { throw DailyFailure(message: "missing location") }
        return model
    }
}
