import SwiftUI
import XCTest
@testable import SpaceHelperApp
@testable import SpaceHelperCore
@testable import SpaceHelperEngine
import SpaceHelperProtocol

@MainActor
final class IndexViewModelTests: XCTestCase {
    func testLargeDirectoryConfirmation() async throws {
        let root = "/fixture", wide = root + "/wide", limit = IndexViewModel.largeDirectoryThreshold
        func item(_ path: String, _ id: Int, _ kind: ItemKind) -> FileMetadata {
            FileMetadata(path: path, identity: .init(deviceID: 1, fileID: UInt64(id)), physicalDeviceID: 1,
                         kind: kind, logicalSize: 1, allocatedSize: 1, dataAllocatedSize: 1, linkCount: 1, cloneID: nil,
                         cloneReferenceCount: 1, flags: 0, extendedFlags: 0, modificationSeconds: 1, modificationNanoseconds: 0)
        }
        let files = (0..<limit).map { item(wide + "/row-\($0)", $0 + 3, .file) }
        let store = IndexStore(rootPath: root, records: [item(root, 1, .directory), item(wide, 2, .directory)] + files)
        var checked = 0
        let partial = store.directoryContents(at: wide, isCancelled: {
            checked += 1
            return checked >= 3
        })
        guard partial == nil, checked == 3 else {
            throw Failure("Cancelled directory enumeration returned a partial listing")
        }
        let model = IndexViewModel(snapshotURL: URL(fileURLWithPath: root + "/test.shidx"))
        model.rootPath = root
        model.controller = IndexController(rootPath: root, store: store, savedFSEventsUUID: nil)
        model.activity = SpaceActivity(root: root)
        var prompts = [Int]()
        var accept = false
        model.confirmLargeDirectory = { path, count in
            prompts.append(count)
            return path == wide && accept
        }
        guard await model.prepareSwipe(to: wide) == nil, prompts.isEmpty else {
            throw Failure("Swipe preview opened a large folder before release")
        }
        let visit = RapidFileVisit(directory: root, interval: .minute, threshold: .mb500, direction: .all,
                                   depth: .smart, sort: .init(), topRow: nil, openedRow: wide)
        model.openRapidFiles(visit)
        await model.waitForContent()
        guard prompts == [limit], model.currentDirectoryPath == root, model.rapidFileVisit == nil, !model.canGoBack else {
            throw Failure("Cancelled large directory changed browsing state")
        }
        accept = true
        model.openDirectory(wide)
        await model.waitForContent()
        guard model.results.count == limit, prompts == [limit, limit] else {
            throw Failure("Approved large directory did not open exactly once")
        }
        model.goBack()
        await model.waitForContent()
        accept = false
        model.goForward()
        await model.waitForContent()
        guard prompts == [limit, limit, limit], model.currentDirectoryPath == root, model.nextDirectoryPath == wide else {
            throw Failure("Cancelled history navigation lost its target or counted descendants")
        }
        let missing = root + "/deleted"
        model.directoryHistory.forward.append(missing)
        model.goForward()
        await model.waitForContent()
        guard prompts.count == 4, model.currentDirectoryPath == root, model.nextDirectoryPath == wide else {
            throw Failure("Skipping a deleted folder bypassed or consumed the next confirmation")
        }
        accept = true
        model.goForward()
        await model.waitForContent()
        model.directoryHistory.back.append(contentsOf: [missing, wide + "/row-0"])
        model.goBack()
        await model.waitForContent()
        guard model.currentDirectoryPath == root, model.nextDirectoryPath == wide, !model.canGoBack else {
            throw Failure("Back did not skip missing and replaced folders")
        }
        model.directoryHistory.back.append(missing)
        model.goBack()
        await model.waitForContent()
        guard !model.canGoBack, model.nextDirectoryPath == wide,
              model.viewPreferences.directoryHistory == model.directoryHistory else {
            throw Failure("Exhausted history retained a deleted destination")
        }
    }

    func testRestrictedCounts() throws {
        let model = IndexViewModel(snapshotURL: FileManager.default.temporaryDirectory.appendingPathComponent("counts.shidx"))
        var status = MonitoringStatus()
        status.issueCounts = [EACCES: 7, EPERM: 4, EIO: 1]
        status.totalIssueCount = 12
        model.publishCoverageStatus(status)
        guard model.scanErrorCount == 1, model.restrictedCounts(in: .simplifiedChinese) == "受限 11 · 已补充 0" else {
            throw Failure("Restricted count included non-permission errors")
        }
        model.restrictedSizes = [
            RestrictedRoot(path: "/fixture/empty", inode: 1, device: 1): TreeSize(bytes: 0, files: 0),
            RestrictedRoot(path: "/fixture/partial", inode: 2, device: 1): TreeSize(bytes: 4096, files: 1, partialGeneration: 1)
        ]
        guard model.issueCount == 12,
              model.restrictedCounts(in: .simplifiedChinese) == "受限 11 · 已补充 2",
              model.restrictedCounts(in: .english) == "Restricted 11 · Measured 2",
              model.restrictedSummary(in: .simplifiedChinese).contains("部分计入 1") else {
            throw Failure("Restricted totals must include zero-byte and partial measurements")
        }
        model.restrictedSizes.removeAll()
        guard model.restrictedCounts(in: .english) == "Restricted 11 · Measured 0" else {
            throw Failure("Cleared measurements still appear in the footer")
        }
        status.issueCounts[EIO] = nil
        status.totalIssueCount = 11
        model.publishCoverageStatus(status)
        guard model.scanErrorCount == 0 else { throw Failure("Permissions counted as scan errors") }
        model.reportConfigurationError("fixture")
        guard model.scanErrorCount == 1 else { throw Failure("A global error must be discoverable") }
    }

    func testDirectorySwipeBoundaries() throws {
        let root = "/fixture"
        let parent = root + "/parent"
        let leaf = parent + "/leaf"
        let model = IndexViewModel(snapshotURL: URL(fileURLWithPath: root + "/index.shidx"))
        model.rootPath = root
        model.openDirectory(parent)
        model.openDirectory(leaf)
        model.openDirectory(root)
        model.goBack()
        guard model.currentDirectoryPath == leaf, model.nextDirectoryPath == root else {
            throw Failure("Could not reproduce a visit to the root after the deepest directory")
        }
        guard model.directorySwipeDestination(.forward) == nil,
              model.directorySwipeDestination(.back) == parent else {
            throw Failure("Swiping beyond the deepest directory offered a jump to the root")
        }
        for (direction, expected) in [(DirectorySwipeGesture.Direction.back, parent), (.back, root),
                                      (.forward, parent), (.forward, leaf)] {
            guard model.directorySwipeDestination(direction) == expected else {
                throw Failure("Directory swipe did not target the adjacent breadcrumb")
            }
            model.openDirectory(expected)
            if expected == root {
                guard model.previousDirectoryPath != nil, model.directorySwipeDestination(.back) == nil else {
                    throw Failure("Swiping beyond the root offered a previously visited directory")
                }
            }
        }
        guard model.directorySwipeDestination(.forward) == nil, !model.hasDirectoryContents else {
            throw Failure("Directory swipes ignored the final level or required loaded contents")
        }
        let jump = IndexViewModel(snapshotURL: URL(fileURLWithPath: root + "/jump.shidx"))
        jump.rootPath = root
        jump.openDirectory(leaf)
        guard jump.directorySwipeDestination(.back, usingHistory: true) == root,
              jump.directorySwipeDestination(.back) == parent else {
            throw Failure("Rapid and breadcrumb navigation did not distinguish a deep jump")
        }
        jump.followHistory(.back)
        guard jump.currentDirectoryPath == root, jump.directorySwipeDestination(.forward, usingHistory: true) == leaf,
              jump.directorySwipeDestination(.forward) == parent else {
            throw Failure("A rapid history swipe lost its forward destination")
        }
        jump.goForward()
        jump.goBack()
        jump.openDirectory(parent)
        guard jump.currentDirectoryPath == parent, !jump.canGoForward else {
            throw Failure("A new click retained the old forward branch")
        }
    }

    func testFailedStartHidesTheCalibrationDate() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("failed-start-\(UUID())")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("missing").path, snapshot = workspace.appendingPathComponent("index.shidx")
        let next = Date(timeIntervalSinceNow: 86_400)
        try CalibrationStore.saveSync(CalibrationJournal(volumeUUID: FSEventsWatcher.volumeUUID(for: root), nextFullCalibrationDate: next),
                                      to: MonitoringFiles(snapshot: snapshot).calibration)
        let model = IndexViewModel(snapshotURL: snapshot)
        defer { model.prepareForTermination() }
        model.rootPath = root
        let updates = ChangeCount { _ = model.nextFullCalibrationDate }
        model.startMonitoring()
        let failed = await eventually { !model.isStarting }
        XCTAssertTrue(failed)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertGreaterThan(updates.count, 0, "The date was never shown")
        XCTAssertNil(model.nextFullCalibrationDate)
    }

    func testLifecycle() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("space-helper-app-selftest-\(UUID().uuidString)")
        let root = workspace.appendingPathComponent("fixture")
        let snapshotURL = workspace.appendingPathComponent("index.shidx")
        defer { try? FileManager.default.removeItem(at: workspace) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("folder"), withIntermediateDirectories: true)
        try Data("alpha".utf8).write(to: root.appendingPathComponent("alpha.txt"))
        try Data("beta".utf8).write(to: root.appendingPathComponent("folder/beta.bin"))
        let model = IndexViewModel(snapshotURL: snapshotURL, calibrationInterval: .infinity)
        defer { model.prepareForTermination() }
        model.rootPath = root.path
        model.startMonitoring()
        guard model.isStarting, !model.canStartMonitoring, !model.canStopMonitoring,
              model.statusText == "正在初始化索引" else {
            throw Failure("Start did not immediately lock the monitoring button and publish its status")
        }
        model.startMonitoring()
        model.query = "alpha"
        model.refresh()
        await model.waitForContent()
        guard model.recordsCount == 4,
              model.results.count == 1,
              model.results.first?.metadata.name == "alpha.txt",
              model.isMonitoring, model.canStopMonitoring, !model.isStarting,
              model.lastQueryDurationMilliseconds > 0,
              model.lastQueryEndToEndMilliseconds >= model.lastQueryDurationMilliseconds,
              model.lastCalibrationDate != nil,
              model.errorMessage == nil else {
            throw Failure("SpaceHelperApp search self-test failed")
        }

        model.query = ""
        model.refresh()
        guard await eventually({ !model.isLoading && model.results.count == 2 }),
              let folder = model.results.first(where: { $0.metadata.name == "folder" }) else {
            throw Failure("SpaceHelperApp directory listing self-test failed")
        }
        try verifyDirectoryOrdering(directory: folder.metadata)
        let fullPage = try await model.localQueries.readForClient(.init(op: .page), directory: folder.id, response: DailyResponse())
        let rowsOnly = try await model.localQueries.readForClient(.init(op: .page, omitPageHistory: true), directory: folder.id,
                                                     response: DailyResponse())
        let deferredReport = try await model.localQueries.readForClient(.init(op: .activity), directory: folder.id,
                                                           response: DailyResponse())
        guard rowsOnly.rows?.map(\.id) == [folder.id + "/beta.bin"],
              rowsOnly.rows == fullPage.rows, rowsOnly.directoryTotals == fullPage.directoryTotals,
              rowsOnly.history == nil, let history = fullPage.history, let deferredHistory = deferredReport.history,
              history.net == deferredHistory.net, history.children == deferredHistory.children else {
            throw Failure("Daily directory rows and deferred history disagree with the combined page")
        }
        guard let upcoming = await model.prepareSwipe(to: folder.id),
              upcoming.content.rows.map(\.metadata.name) == ["beta.bin"],
              model.currentDirectoryPath == root.path, model.results.contains(folder),
              model.directoryPresentation(for: folder.id) == nil else {
            throw Failure("Preparing an uncached swipe changed the current directory")
        }
        model.open(folder)
        guard model.currentDirectoryPath == folder.id, model.canGoBack, model.results.isEmpty,
              !model.hasDirectoryContents else {
            throw Failure("An uncached directory did not navigate immediately with its own loading state")
        }
        model.goBack()
        guard model.currentDirectoryPath == root.path, model.canGoForward,
              model.hasDirectoryContents, model.results.contains(folder) else {
            throw Failure("Back navigation waited for a read or hid an available snapshot")
        }
        model.goBack()
        guard model.currentDirectoryPath == root.path else { throw Failure("Back wrapped at the first page") }
        model.goForward()
        model.goForward()
        guard model.currentDirectoryPath == folder.id, !model.canGoForward else {
            throw Failure("Forward navigation waited for data or wrapped at the last page")
        }
        guard await eventually({ !model.isLoading && model.currentDirectoryPath == folder.metadata.path }),
              model.results.map(\.metadata.name) == ["beta.bin"] else {
            throw Failure("SpaceHelperApp directory navigation self-test failed")
        }
        guard model.canGoBack, !model.canGoForward else { throw Failure("Missing initial back history") }
        model.goBack()
        guard await eventually({ model.canGoForward }), model.currentDirectoryPath == root.path, !model.canGoBack else {
            throw Failure("Back navigation did not restore the root")
        }
        model.goForward()
        guard model.canGoBack, model.currentDirectoryPath == folder.id, !model.canGoForward,
              model.results.map(\.metadata.name) == ["beta.bin"] else {
            throw Failure("Forward navigation did not restore the folder")
        }
        model.goBack()
        guard await eventually({ model.canGoForward }) else { throw Failure("Missing forward history") }
        model.openDirectory(folder.id)
        guard await eventually({ model.canGoBack }), !model.canGoForward else {
            throw Failure("Opening a directory did not discard the forward branch")
        }
        model.goToParent()
        guard await eventually({ !model.isLoading && model.currentDirectoryPath == root.path && model.results.count == 2 }) else {
            throw Failure("SpaceHelperApp parent navigation self-test failed")
        }
        guard model.mapSummary(minimumAllocated: .max).visible.isEmpty,
              model.mapSummary(minimumAllocated: 0).visible.count == 2 else {
            throw Failure("Changing the map minimum reused the previous filter")
        }
        let mapUpdates = ChangeCount { _ = model.mapSummary(minimumAllocated: 0) }
        try Data("gamma".utf8).write(to: root.appendingPathComponent("gamma.txt"))
        guard await eventually({ model.recordsCount == 5 && model.sessionChangeBytes > 0 && model.directoryChanges[root.appendingPathComponent("gamma.txt").path] != nil && model.directoryTrend != nil }),
              model.availableCapacity > 0 else {
            throw Failure("SpaceHelperApp change tracking self-test failed: records=\(model.recordsCount) session=\(model.sessionChangeBytes) changes=\(model.directoryChanges) trend=\(model.directoryTrend?.points.count ?? 0) capacity=\(model.availableCapacity)")
        }

        guard mapUpdates.count > 0, model.mapSummary(minimumAllocated: 0).ordered.count == 3 else {
            throw Failure("A warm map summary missed a directory change")
        }

        model.openDirectory(folder.id)
        guard let destination = await model.prepareSwipe(to: root.path), destination.report.trend != nil else {
            throw Failure("Missing trend for prepared parent page")
        }
        let trendUpdates = ChangeCount { _ = model.directoryTrend }
        let rowUpdates = ChangeCount { _ = model.results }
        model.openPreparedDirectory(destination)
        // Clearing and refilling either nonempty value would require two writes.
        guard trendUpdates.count <= 1, rowUpdates.count <= 1, model.directoryTrend == destination.report.trend,
              model.currentDirectoryPath == root.path, model.results.count == 3,
              model.currentDirectoryTotals == destination.content.totals,
              model.directoryChanges == destination.report.children else {
            throw Failure("Swipe published a blank or mismatched dashboard before the destination was ready")
        }
        for query in ["missing", "beta", "alpha"] {
            model.query = query
            model.refresh()
        }
        guard await eventually({ !model.isLoading && model.results.map(\.metadata.name) == ["alpha.txt"] }) else {
            throw Failure("SpaceHelperApp stale query self-test failed")
        }
        try? await Task.sleep(for: .milliseconds(200))
        guard model.results.map(\.metadata.name) == ["alpha.txt"] else {
            throw Failure("SpaceHelperApp applied a stale query result")
        }
        model.calibrate()
        guard await eventually({ !model.isCalibrating && model.statusText == "校准完成" }),
              model.lastCalibrationDurationMilliseconds > 0,
              model.lastCalibrationDate != nil,
              model.results.map(\.metadata.name) == ["alpha.txt"] else {
            throw Failure("SpaceHelperApp calibration self-test failed")
        }
        model.query = ""
        model.refresh()
        guard await eventually({ !model.isLoading && model.results.count == 3 }),
              let folder = model.results.first(where: { $0.metadata.name == "folder" }) else {
            throw Failure("SpaceHelperApp local calibration listing self-test failed")
        }
        model.open(folder)
        guard await eventually({ !model.isLoading && model.currentDirectoryPath == folder.metadata.path }) else {
            throw Failure("SpaceHelperApp local calibration navigation self-test failed")
        }
        model.calibrateCurrentDirectory()
        guard await eventually({ !model.isCalibrating && model.statusText == "校准完成" }),
              model.lastLocalCalibrationDate != nil,
              model.lastCalibrationDirectoryCount > 0 else {
            throw Failure("SpaceHelperApp local calibration self-test failed")
        }
        var presentationStatus = MonitoringStatus()
        guard InterfaceLanguage.simplifiedChinese.text(IndexViewModel.monitoringStatusMessage(for: presentationStatus)) == "正在补齐变化" else {
            throw Failure("SpaceHelperApp queue status presentation self-test failed")
        }
        presentationStatus.eventQueueCaughtUp = true
        guard InterfaceLanguage.simplifiedChinese.text(IndexViewModel.monitoringStatusMessage(for: presentationStatus)) == "监控中" else {
            throw Failure("SpaceHelperApp caught-up presentation self-test failed")
        }
        presentationStatus.totalIssueCount = 12
        presentationStatus.hasIncompleteSubtrees = true
        guard InterfaceLanguage.simplifiedChinese.text(IndexViewModel.monitoringStatusMessage(for: presentationStatus)) == "监控中 · 12 个路径未覆盖",
              IndexViewModel.indexedSpaceDetail(issueCount: 12, hasIncompleteSubtrees: true) == "按路径 · 12 个路径未覆盖" else {
            throw Failure("SpaceHelperApp incomplete coverage presentation self-test failed")
        }
        presentationStatus.eventQueueCaughtUp = false
        guard InterfaceLanguage.simplifiedChinese.text(IndexViewModel.monitoringStatusMessage(for: presentationStatus)) == "补扫中 · 12 个路径未覆盖" else {
            throw Failure("SpaceHelperApp rescan status presentation self-test failed")
        }
        presentationStatus.oldestEventAgeMilliseconds = 7.5 * 60_000
        guard InterfaceLanguage.simplifiedChinese.text(IndexViewModel.monitoringStatusMessage(for: presentationStatus)) == "正在补齐变化 · 落后 7 分钟",
              InterfaceLanguage.english.text(IndexViewModel.monitoringStatusMessage(for: presentationStatus)) == "Catching Up · 7 minutes behind" else {
            throw Failure("SpaceHelperApp backlog presentation self-test failed")
        }
        presentationStatus.oldestEventAgeMilliseconds = 0
        presentationStatus.isWaitingForStartupHistory = true
        guard InterfaceLanguage.simplifiedChinese.text(IndexViewModel.monitoringStatusMessage(for: presentationStatus)) == "正在核对启动历史",
              InterfaceLanguage.english.text(IndexViewModel.monitoringStatusMessage(for: presentationStatus)) == "Verifying Startup History" else {
            throw Failure("SpaceHelperApp startup history status presentation self-test failed")
        }

        model.stopMonitoring()
        guard await eventually({ !model.isStopping }), model.results.isEmpty else {
            throw Failure("SpaceHelperApp stop self-test failed")
        }
        model.startMonitoring()
        guard await eventually({ !model.isLoading && model.recordsCount == 5 && model.results.count == 3 }),
              model.lastCalibrationDate != nil,
              model.lastLocalCalibrationDate != nil else {
            throw Failure("SpaceHelperApp snapshot restart self-test failed: records=\(model.recordsCount) results=\(model.results.map(\.metadata.name)) loading=\(model.isLoading) calibration=\(String(describing: model.lastCalibrationDate)) error=\(String(describing: model.errorMessage))")
        }
        model.changeInterval = .day
        guard await eventually({ model.directoryTrend != nil }) else {
            throw Failure("SpaceHelperApp persistent history self-test failed")
        }
        model.changeInterval = .minute
        try await model.checkHistoryResponsiveness()
        guard await eventually({ !model.isStopping }) else {
            throw Failure("SpaceHelperApp final stop self-test failed")
        }
        try await verifyCalibrationRestore(snapshotURL: snapshotURL, root: root)
        try Data("broken".utf8).write(to: snapshotURL)
        let historyURL = ChangeHistoryStore.activityURL(for: snapshotURL)
        try Data("broken".utf8).write(to: historyURL)
        model.startMonitoring()
        guard await eventually({ !model.isLoading && model.recordsCount == 5 && model.results.count == 3 }) else {
            throw Failure("SpaceHelperApp corrupt snapshot recovery self-test failed")
        }
        model.stopMonitoring()
        guard await eventually({ !model.isStopping }) else {
            throw Failure("SpaceHelperApp corrupt snapshot stop self-test failed")
        }
    }

    private func verifyDirectoryOrdering(directory: FileMetadata) throws {
        func row(_ i: Int, size: Int64) -> SearchResult {
            let name = "item-\(i)"
            let record = directory.replacing(path: PathRules.join(directory.path, name), name: name)
            return SearchResult(metadata: record, totals: DirectoryTotals(logicalSize: size, allocatedSize: size,
                                                                          fileCount: size, directoryCount: 0, uniqueAllocatedSize: size))
        }
        let source = (0..<300).map { row($0, size: Int64($0)) }
        let a = SearchResult(metadata: directory.replacing(path: "/a/z", name: "z"), totals: source[1].totals)
        let b = SearchResult(metadata: directory.replacing(path: "/b/a", name: "a"), totals: source[2].totals)
        let rapid = RapidChangePage(rows: [b, a], changes: [a.id: -200, b.id: 100])
        guard b.rapidGrowthNeedsReview(3), !b.rapidGrowthNeedsReview(2),
              !a.rapidGrowthNeedsReview(-200), !SearchResult(metadata: a.metadata, totals: nil).rapidGrowthNeedsReview(1)
        else { throw Failure("Rapid growth review must require a known size below a positive change") }
        guard rapid.growth == 100, rapid.shrinkage == -200, rapid.listed == -100,
              rapid.ordered(by: .init()).rows == [a, b],
              rapid.ordered(by: .init(field: .name, ascending: true)).rows == [a, b],
              rapid.ordered(by: .init(field: .allocated, ascending: false)).rows == [b, a] else {
            throw Failure("Rapid change order lost magnitude, relative path or allocated size")
        }
        let model = IndexViewModel(snapshotURL: FileManager.default.temporaryDirectory.appendingPathComponent("rapid-order.shidx"))
        let origin = model.currentDirectoryPath
        let original = model.viewPreferences
        let presentation = DirectoryPresentation(rows: [b, source[0], a], totals: nil, uncoveredPaths: [],
                                                 changes: rapid.changes, interval: model.changeInterval,
                                                 revision: nil, order: nil)
        model.openRapidFiles(.init(directory: origin, interval: model.changeInterval, threshold: .mb500,
                                   direction: .all, depth: .smart, sort: .init(), topRow: nil, openedRow: origin, mode: .analysis))
        guard model.tableRows(for: presentation) == [a, b, source[0]] else {
            throw Failure("Temporary file list must rank large decreases before smaller increases")
        }
        model.sort(by: .change)
        guard model.tableRows(for: presentation) == [source[0], b, a] else {
            throw Failure("Temporary file list did not reverse magnitude order")
        }
        var restoredMode: DirectoryTableMode?
        model.returnToRapidChanges { restoredMode = $0.mode }
        guard restoredMode == .analysis, model.viewPreferences == original, model.rapidFileVisit == nil else {
            throw Failure("Temporary file list changed the saved directory preferences")
        }
        let mapRows = SpaceMapSummary(rows: source, minimumAllocated: 0).ordered
        guard SpaceMapDetailsView.ordered(mapRows, by: .init(field: .allocated, ascending: false)) == mapRows,
              SpaceMapDetailsView.ordered(mapRows, by: .init(field: .allocated)) == source,
              SpaceMapDetailsView.ordered(mapRows, by: .init(field: .name)) == source else {
            throw Failure("Space map detail order lost sizes or natural names")
        }
        for field in [DirectorySort.name, .allocated, .logical, .files] {
            for ascending in [false, true] {
                let comparators = [field.comparator(ascending: ascending), KeyPathComparator<SearchResult>(\.metadata.path)]
                let order = DirectoryRowOrder(comparators: comparators)
                var previous = source
                let token = order.sort(&previous, previous: [], priorOrder: nil)
                guard token == order else { throw Failure("Expected a strict directory order") }
                var edited = Array(source.dropFirst(4).reversed())
                edited[0] = row(299, size: 4)
                edited.append(row(301, size: 5))
                let expected = edited.sorted(using: comparators)
                let replacements = [row(299, size: 4), row(301, size: 5)]
                let paths = Set(source.prefix(4).map(\.id) + replacements.map(\.id))
                guard order.applying(paths: paths, replacements: replacements, to: previous) == expected else {
                    throw Failure("Incremental directory rows differ for \(field)")
                }
                _ = order.sort(&edited, previous: previous, priorOrder: token)
                guard edited == expected else { throw Failure("Sparse directory sort differs for \(field)") }
            }
        }
        // Introduce equal keys, then reverse the source order. The next
        // refresh must recover the stable input order within the tied group.
        let order = DirectoryRowOrder(comparators: [DirectorySort.allocated.comparator(ascending: true)])
        var previous = source
        let token = order.sort(&previous, previous: [], priorOrder: nil)
        let equalKey = row(301, size: 3)
        guard order.applying(paths: [equalKey.id], replacements: [equalKey], to: previous) == nil else {
            throw Failure("An incremental tie needs a full directory read")
        }
        var tied = source + [equalKey]
        let expected = tied.sorted(using: order.comparators)
        let tiedToken = order.sort(&tied, previous: previous, priorOrder: token)
        guard tiedToken == nil, tied == expected else { throw Failure("Directory sort tie insertion failed") }
        var reversed = Array(tied.reversed())
        let reversedExpected = reversed.sorted(using: order.comparators)
        _ = order.sort(&reversed, previous: tied, priorOrder: tiedToken)
        guard reversed == reversedExpected else { throw Failure("Directory sort lost stable ties") }
    }

    private func verifyCalibrationRestore(snapshotURL: URL, root: URL) async throws {
        let now = Date()
        let old = now.addingTimeInterval(-4 * 86_400)
        var status = MonitoringStatus()
        status.isWatching = true
        status.lastCalibrationDate = old
        var journal = CalibrationJournal()
        guard journal.restorableFullDate(from: status, at: now) == nil else {
            throw Failure("An index still replaying events established a calibration baseline")
        }
        status.isCaughtUp = true
        status.eventQueueCaughtUp = true
        for invalid in [nil, now.addingTimeInterval(60)] {
            status.lastCalibrationDate = invalid
            guard journal.restorableFullDate(from: status, at: now) == nil else {
                throw Failure("A missing or future date postponed a calibration")
            }
        }
        status.lastCalibrationDate = old
        for flag in [\MonitoringStatus.isWaitingForStartupHistory, \.hasIncompleteSubtrees, \.isRebuilding] {
            status[keyPath: flag] = true
            guard journal.restorableFullDate(from: status, at: now) == nil else {
                throw Failure("An unverified calibration baseline was accepted")
            }
            status[keyPath: flag] = false
        }
        guard let date = journal.restorableFullDate(from: status, at: now), date == old else {
            throw Failure("Lost the original snapshot calibration date")
        }
        journal.recordFull(allocated: 1, deviation: 0, baseDays: 3, date: date)
        guard journal.fullDue(at: now, interval: 259_200),
              journal.restorableFullDate(from: status, at: now) == nil,
              CalibrationJournal(lastPartialCalibrationDate: now).restorableFullDate(from: status, at: now) == nil,
              CalibrationJournal(nextFullCalibrationDate: now).restorableFullDate(from: status, at: now) == nil else {
            throw Failure("Restoring a baseline displaced an existing or overdue calibration")
        }

        // Reopen a current checkpoint with no scheduling journal and automatic calibration enabled.
        let url = snapshotURL.deletingLastPathComponent().appendingPathComponent("without-journal.shidx")
        let snapshots = SnapshotStore()
        try snapshots.save(snapshots.load(from: snapshotURL, expectedRoot: root.path), to: url)
        let saved = try snapshots.load(from: url, expectedRoot: root.path)
        let restored = IndexViewModel(snapshotURL: url)
        defer { restored.prepareForTermination() }
        restored.rootPath = root.path
        restored.startMonitoring()
        guard let original = snapshots.store(from: saved).lastCalibrationDate,
              await eventually({ !restored.isLoading && restored.nextFullCalibrationDate != nil }),
              restored.nextFullCalibrationDate == original.addingTimeInterval(3 * 86_400),
              restored.lastCalibrationDate == original, !restored.isCalibrating,
              restored.lastCalibrationDirectoryCount == 0 else {
            throw Failure("Opening a recent snapshot without its journal triggered another full scan")
        }
    }
}

private extension IndexViewModel {
    func checkHistoryResponsiveness() async throws {
        guard let historyURL else { throw Failure("Missing history URL") }
        var enqueued = false
        try await checkIndexContention("history checkpoint and clear") {
            maintenance?.saveHistoryIfDue(revision: .max, now: .distantFuture)
            enqueued = maintenance?.isSavingHistory == true
            clearChangeHistory()
        }
        let historyQueue = historyQueue
        await Task.detached { historyQueue.sync {} }.value
        guard enqueued, !FileManager.default.fileExists(atPath: historyURL.path) else {
            throw Failure("Queued checkpoint did not precede clearing history")
        }
        let folder = results.first(where: { $0.metadata.kind == .directory })?.id
        var responsive = false
        try await checkIndexContention("directory navigation and stop") {
            if let folder {
                openDirectory(folder)
                let moved = currentDirectoryPath == folder && canGoBack
                goBack()
                responsive = moved && currentDirectoryPath == rootPath && canGoForward
            }
            stopMonitoring()
        }
        guard responsive, isStopping, statusText == "正在停止并保存",
              !canStartMonitoring, !canStopMonitoring else {
            throw Failure("Index contention delayed directory navigation or the stopping status")
        }
    }

    private func checkIndexContention(_ operation: String, perform: () -> Void) async throws {
        guard let controller else { throw Failure("Missing index during \(operation)") }
        let release = DispatchSemaphore(value: 0)
        await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .utility).async {
                controller.withStore { _ in
                    ready.resume()
                    _ = release.wait(timeout: .now() + 2)
                }
            }
        }
        let started = ContinuousClock.now
        perform()
        let elapsed = started.duration(to: .now)
        release.signal()
        guard elapsed < .milliseconds(750) else {
            throw Failure("\(operation) blocked the main actor for \(elapsed)")
        }
    }
}

@MainActor final class ReadingQualityTests: XCTestCase {
    private func ready() -> MonitoringStatus {
        var status = MonitoringStatus()
        status.isWatching = true
        status.isCaughtUp = true
        status.eventQueueCaughtUp = true
        return status
    }

    func testPendingSurvivesCatchUpAndPermissionIssuesAreNotLost() {
        var status = ready()
        status.pendingVerificationSince = Date(timeIntervalSince1970: 1_800_000_000)
        status.issueCounts = [EACCES: 2, EPERM: 1, EIO: 4]
        status.totalIssueCount = 7
        var quality = ReadingQuality(basis: .estimated)
        quality.include(IndexHealth(status), name: "Example")
        XCTAssertEqual(quality.primary(in: .space), .pending)
        XCTAssertEqual(quality.primary(in: .changes), .pending)
        XCTAssertEqual(quality.notices.first { $0.issue == .permission }?.count, 3)
        XCTAssertEqual(quality.notices.first { $0.issue == .uncovered }?.count, 4)
        XCTAssertTrue(quality.details(.english).first?.contains("Example") == true)
        XCTAssertEqual(quality.title(.english), "Pending verification")
        XCTAssertEqual(quality.title(.simplifiedChinese), "待核对")
        status.pendingVerificationSince = nil
        var partial = ReadingQuality(basis: .byPath)
        partial.include(IndexHealth(status), name: "Example")
        XCTAssertEqual(partial.primary(), .permission)
        var complete = ReadingQuality(basis: .estimated)
        complete.include(IndexHealth(ready()), name: "Example")
        XCTAssertFalse(complete.hasWarning)
        XCTAssertEqual(complete.title(.simplifiedChinese), "已同步")
    }

    func testCoverageAndUncertaintyHaveDifferentScopes() {
        var status = ready()
        status.isCheckingReferences = true
        var quality = ReadingQuality(basis: .estimated)
        quality.include(IndexHealth(status), name: "/")
        quality.add(.gap)
        XCTAssertEqual(quality.primary(in: .space), .checkingShares)
        XCTAssertEqual(quality.primary(in: .changes), .gap)
        var paths = ReadingQuality(basis: .byPath)
        paths.include(IndexHealth(status), name: "/")
        XCTAssertTrue(paths.notices.isEmpty)
        var incomplete = paths
        incomplete.add(.limited)
        incomplete.add(.partial)
        XCTAssertNil(incomplete.primary(in: .space))
        XCTAssertEqual(incomplete.primary(in: .changes), .partial)
        paths.omit([.init(name: "Offline", reason: .notConnected), .init(name: "Waiting", reason: .notScanned)])
        XCTAssertTrue(paths.hasOmissions)
        XCTAssertEqual(paths.details(.simplifiedChinese).prefix(2).map { $0.components(separatedBy: " · ").first! }, ["Offline", "Waiting"])
    }

    func testHistoricalEstimateIsIndependentOfLiveCoverageAndRespectsUnknownSizes() {
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        var page = HistoricalDirectoryPage(at: time, directory: .init(path: "/r", estimatedBytes: 0, detailsMissing: false), children: [])
        var quality = ReadingQuality.history(page, omitted: [])
        XCTAssertEqual(quality.title(.simplifiedChinese), "历史估算")
        var status = ready()
        status.issueCounts = [EPERM: 1]
        status.isRootUnavailable = true
        status.pendingVerificationSince = time + 300
        quality.include(IndexHealth(status), name: "Original")
        XCTAssertEqual(quality.notices.map(\.issue), [.anchorPending])
        XCTAssertEqual(quality.primary(in: .space), .anchorPending)
        XCTAssertNil(quality.primary(in: .changes))
        page.estimateInterrupted = true
        page.coverageSummarized = true
        page.change = .init(coverage: .init(from: time - 10, through: time, incomplete: true, limited: true),
                            net: 20, children: [:], unknownChildren: ["/r/a"], directories: nil)
        let interrupted = ReadingQuality.history(page, omitted: [.init(name: "Missing", reason: .unreadable)])
        XCTAssertEqual(interrupted.primary(in: .space), .interrupted)
        XCTAssertTrue(interrupted.notices.contains { $0.issue == .partial })
        XCTAssertTrue(interrupted.notices.contains { $0.issue == .uncovered })
        XCTAssertTrue(interrupted.notices.contains { $0.issue == .limited })
        XCTAssertEqual(ReadingQuality.history(nil, omitted: []).primary(), .unavailable)
        if case .unavailable = HistoricalOccupancy(page) {} else { XCTFail("Interrupted history cannot report zero") }
    }

    func testMenuRateRecoversWithFreshCoverageWhileVerificationNoticeStays() {
        let start = Date(timeIntervalSince1970: 360_000)
        var quality = ReadingQuality(basis: .estimated)
        quality.add(.pending, source: "Data", since: start)
        var readings = StatusItemReadings(folderName: "Data", rate: 125, folderQuality: quality)
        XCTAssertNil(readings.displayedRate)
        readings.rateWindowStart = start - 1
        XCTAssertNil(readings.displayedRate)
        readings.rateWindowStart = start + 1
        XCTAssertEqual(readings.displayedRate, 125)
        XCTAssertTrue(readings.summary(in: .english).contains("Pending verification"))
        XCTAssertEqual(quality.primary(), .pending)
        readings.rate = 0
        XCTAssertEqual(readings.displayedRate, 0)
        quality.add(.offline, source: "Data")
        readings.folderQuality = quality
        XCTAssertNil(readings.displayedRate)
    }

    func testMenuKeepsCapacityIndependentAndDoesNotReportUnverifiedRateAsZero() throws {
        _ = NSApplication.shared
        var prefs = StatusItemPreferences()
        prefs.display = .twoLines
        prefs.first = .locationSize
        prefs.second = .locationRate
        var readings = StatusItemReadings(diskName: "System", total: 500, free: 40, folderName: "Data", size: 7000, rate: 0)
        let clean = StatusItemGraphic(preferences: prefs, readings: readings)
        var quality = ReadingQuality(basis: .estimated)
        quality.add(.pending, source: "Data", since: Date())
        readings.folderQuality = quality
        let alert = StatusItemGraphic(preferences: prefs, readings: readings)
        XCTAssertEqual(alert.values.last, .unavailable)
        XCTAssertNotEqual(clean.values.last, .unavailable)
        XCTAssertEqual(alert.values.first, clean.values.first)
        XCTAssertNil(quality.headerIssue)
        XCTAssertTrue(readings.summary(in: .english).contains("Pending verification"))
        XCTAssertEqual(alert.image().size.width, clean.image().size.width)
        XCTAssertEqual(alert.image().size.height, clean.image().size.height)
        readings.folderQuality = nil
        readings.otherAlerts = quality.notices
        XCTAssertEqual(StatusItemGraphic(preferences: prefs, readings: readings), clean)
        XCTAssertTrue(readings.summary(in: .english).contains("Pending verification"))
        XCTAssertEqual(readings.reading(.locationRate), clean.values.last)
        XCTAssertEqual(readings.reading(.diskUsage).number, "92")
        try StatusItemGraphic.checkLayout()
    }

    func testRoutineNoticesRemainInDetailsWithoutMaskingWriteFailures() {
        var quality = ReadingQuality(basis: .estimated)
        quality.add(.permission, source: "/", count: 350)
        quality.add(.pending, source: "Backup", since: Date())
        quality.add(.gap)
        quality.add(.limited)
        XCTAssertNil(quality.headerIssue)
        let details = quality.details(.simplifiedChinese)
        XCTAssertTrue(details.contains { $0.contains("Backup") && $0.contains("待核对") })
        XCTAssertTrue(details.contains { $0.contains("访问受限") && $0.contains("350") })
        quality.add(.failed)
        XCTAssertEqual(quality.headerIssue, .failed)
        quality.add(.unsavedHistory)
        XCTAssertEqual(quality.headerIssue, .unsavedHistory)
    }

    func testOffscreenMonitoringNotesInBothLanguages() throws {
        _ = NSApplication.shared
        var quality = ReadingQuality(basis: .estimated)
        quality.add(.pending, source: "Backup", since: Date(timeIntervalSince1970: 1_800_000_000))
        quality.add(.permission, source: "/", count: 3)
        quality.omit([.init(name: "Archive", reason: .notConnected)])
        for language in InterfaceLanguage.allCases {
            for scale in InterfaceScale.allCases {
                let compact = MonitoringNotesButton { [] }
                    .environment(\.readingQuality, quality).environment(\.interfaceScale, scale)
                    .environment(\.interfaceLanguage, language)
                let size = NSHostingView(rootView: compact).fittingSize
                XCTAssertLessThanOrEqual(size.height, scale.points(DashboardPanelMetrics.headerHeight))
                XCTAssertLessThanOrEqual(size.width, scale.points(26))
                let details = QualityDetails(quality: quality, otherAlerts: [.init(issue: .pending, source: "Other")])
                    .environment(\.interfaceScale, scale).environment(\.interfaceLanguage, language)
                let panel = NSHostingView(rootView: details).fittingSize
                XCTAssertEqual(panel.width, scale.points(310), accuracy: 1)
                XCTAssertGreaterThan(panel.height, scale.points(75))
            }
        }
    }
}
