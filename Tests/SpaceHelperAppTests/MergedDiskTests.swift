import os
import XCTest
@testable import SpaceHelperApp
@testable import SpaceHelperCore
@testable import SpaceHelperEngine
import SpaceHelperProtocol

/// The answers for a folder together with the disks below it, compared with the records of each.
@MainActor
final class MergedQueryTests: XCTestCase {
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var pending = [CheckedContinuation<Void, Never>]()
        private var open = false
        var count: Int { lock.withLock { pending.count } }
        func wait() async {
            await withCheckedContinuation { token in
                let resume = lock.withLock {
                    if open { return true }
                    pending.append(token)
                    return false
                }
                if resume { token.resume() }
            }
        }
        func resume() {
            let tokens = lock.withLock {
                open = true
                defer { pending.removeAll() }
                return pending
            }
            for token in tokens { token.resume() }
        }
    }

    private func bounded(_ primary: any DirectoryQueries, _ others: [MergedDirectoryQueries.Disk],
                         connections: @escaping @MainActor (String) async -> [DiskConnection] = { _ in [] }) -> MergedDirectoryQueries {
        MergedDirectoryQueries(own: primary, disks: others, pages: MergedPages(slots: DiskReadSlots(maximumWait: .milliseconds(150))),
                               connections: connections)
    }

    func testTransportCancellationIsReadOnlyAndDiscardsOnlyTheReturnedToken() async throws {
        for op: DailyRequest.Operation in [.page, .rapid, .chart, .activity, .paths, .coverage,
                                           .directoryCount, .capacity, .historicalDirectory] {
            XCTAssertTrue(op.supportsCancellation)
        }
        for op: DailyRequest.Operation in [.calibrate, .clear, .clearDiagnostics, .drain, .synchronize, .releaseHistoricalPage] {
            XCTAssertFalse(op.supportsCancellation)
        }
        let id = UUID()
        let request = DailyRequest(op: .historicalDirectory, id: id, directory: "/r/d", changesByPath: true)
        let page = try await disk.historicalDirectory(directory: "/r/d", at: start, through: end)
        var response = DailyResponse(root: "/r/d")
        XCTAssertNil(request.discardedPage(in: response))
        response.historicalDirectory = page
        let release = try XCTUnwrap(request.discardedPage(in: response))
        XCTAssertEqual(release.op, .releaseHistoricalPage)
        XCTAssertEqual(release.id, id)
        XCTAssertEqual(release.directory, request.directory)
        XCTAssertEqual(release.analysisSnapshot, page.analysisID)
        XCTAssertEqual(release.changesByPath, true)
        XCTAssertNil(release.discardedPage(in: response))
    }

    func testBlockedIndexDoesNotOccupyTheSharedHistoryPermit() async throws {
        let blocked = disk, healthy = own
        let controller = try XCTUnwrap(blocked.controller)
        let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            controller.withStore { _ in
                started.signal()
                _ = release.wait(timeout: .now() + 5)
            }
        }
        XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
        defer { release.signal() }
        let slow = Task { try await blocked.historicalDirectory(directory: "/r/d", at: start, through: end) }
        defer { slow.cancel() }
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(controller.workBudget.counts.running, 0)
        let combined = bounded(healthy, [part(blocked, size: 1300)])
        let page = try await combined.historicalDirectory(directory: "/r", at: start, through: end)
        XCTAssertEqual(page.directory.estimatedBytes, 310)
        XCTAssertEqual(combined.pages[page.analysisID]?.uncounted, [.init(name: "d", reason: .unreadable)])
        slow.cancel()
        do { _ = try await slow.value; XCTFail("published while locked") } catch is CancellationError {}
        XCTAssertEqual(controller.workBudget.counts.queued, 0)
        release.signal()
        let all = try await combined.historicalDirectory(directory: "/r", at: start, through: end)
        XCTAssertEqual(all.directory.estimatedBytes, 1610)
    }

    func testBlockedPrimaryStillLaunchesOtherVolumesAndBoundsExactQuery() async throws {
        let gate = Gate(), healthy = OSAllocatedUnfairLock(initialState: 0)
        defer { gate.resume() }
        let blocked = RemoteDirectoryQueries(id: UUID(), rootPath: "/r") { _ in
            await gate.wait()
            throw ServiceFailure.busy
        }
        let local = disk
        let fast = RemoteDirectoryQueries(id: UUID(), rootPath: "/r/d") { request in
            healthy.withLock { $0 += 1 }
            return try await local.answer(request, response: DailyResponse(root: "/r/d"), calibrate: { _ in }, clear: {})
        }
        let combined = bounded(blocked, [.init(path: "/r/d", volumeUUID: "d", name: "d", queries: fast,
                                               size: 1300, earliest: nil, lastReading: nil)])
        let start = ContinuousClock.now
        let totals = await combined.directoryTotals(at: "/r")
        XCTAssertNil(totals)
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
        XCTAssertEqual(healthy.withLock { $0 }, 1)
        XCTAssertEqual(gate.count, 1)
        let other = await combined.directoryTotals(at: "/r/d")
        XCTAssertEqual(other?.allocatedSize, 1300)
        let states = await combined.activityPaths(["/r/a", "/r/d/x"], includeHistory: false, interval: week)
        XCTAssertNil(states["/r/a"])
        XCTAssertNotNil(states["/r/d/x"])
    }

    func testSaturationAndCancellationKeepOnlyUnfinishedSlots() async throws {
        let slots = DiskReadSlots(), gate = Gate()
        defer { gate.resume() }
        let jobs = (0..<4).map { _ in Task {
            try await slots.window(.seconds(10)).one("busy") { await gate.wait(); return 1 }
        } }
        let full = await eventually { gate.count == 4 }
        XCTAssertTrue(full)
        for job in jobs { job.cancel() }
        for job in jobs {
            do { _ = try await job.value; XCTFail("cancelled read returned") } catch is CancellationError {}
        }
        let replies: [Int?] = try await slots.window(.seconds(1)).read(["busy", "ok", "bad"], key: { $0 }, missing: { nil }) { key in
            if key == "bad" { throw ServiceFailure.busy }
            return 42
        }
        XCTAssertEqual(replies, [nil, 42, nil])
        XCTAssertFalse(slots.start("busy"))
        gate.resume()
        let reusable = await eventually {
            guard slots.start("busy") else { return false }
            slots.end("busy")
            return true
        }
        XCTAssertTrue(reusable)
    }

    func testNestedBoundaryUsesRemainingTimeAndDoesNotPublishPartialRanking() async throws {
        let local = disk, gate = Gate(), began = ContinuousClock.now
        defer { gate.resume() }
        let delayed = RemoteDirectoryQueries(id: UUID(), rootPath: "/r/d") { request in
            if request.op == .activity { try await Task.sleep(for: .milliseconds(90)) }
            if request.op == .page { await gate.wait() }
            return try await local.answer(request, response: DailyResponse(root: "/r/d"), calibrate: { _ in }, clear: {})
        }
        let combined = bounded(own, [.init(path: "/r/d", volumeUUID: "d", name: "d", queries: delayed,
                                            size: 1300, earliest: nil, lastReading: nil)])
        do {
            _ = try await combined.rapidPage(directory: "/r", interval: week, threshold: all, direction: .all, depth: .one)
            XCTFail("missing boundary size")
        } catch ServiceFailure.busy {}
        XCTAssertEqual(gate.count, 1)
        XCTAssertLessThan(began.duration(to: .now), .milliseconds(230))
    }

    func testConnectionTimeoutPreservesHealthyHistoryAndFlagsOnlyMissingVolume() async throws {
        let gate = Gate()
        defer { gate.resume() }
        let combined = bounded(own, [part(disk, size: 1300), part(inner, size: 2050)]) { key in
            if key == "/r/d/n" { await gate.wait() }
            return []
        }
        let page = try await combined.historicalDirectory(directory: "/r", at: start, through: end)
        let id = try XCTUnwrap(page.analysisID)
        XCTAssertEqual(combined.pages[id]?.uncounted, [.init(name: "n", reason: .unreadable)])
        XCTAssertEqual(combined.pages[id]?.parts.count, 1)
        XCTAssertEqual(page.directory.estimatedBytes, 1610)
        do {
            _ = try await combined.historicalRapid(directory: "/r", snapshotID: id, interval: week,
                                                   threshold: all, direction: .all, depth: .deepest)
            XCTFail("incomplete ranking")
        } catch ServiceFailure.busy {}
        gate.resume()
        let next = try await combined.historicalDirectory(directory: "/r", at: start, through: end)
        XCTAssertEqual(next.directory.estimatedBytes, 3660)
        XCTAssertEqual(combined.pages[id]?.parts.count, 1)
    }

    func testLateRemotePageCannotRetainOrOverwriteAcceptedSnapshots() async throws {
        let gate = Gate(), released = OSAllocatedUnfairLock(initialState: [UUID]())
        defer { gate.resume() }
        let original = try await disk.historicalDirectory(directory: "/r/d", at: start, through: end)
        let token = try XCTUnwrap(original.analysisID)
        let remote = RemoteDirectoryQueries(id: UUID(), rootPath: "/r/d") { request in
            var reply = DailyResponse(root: "/r/d")
            if request.op == .releaseHistoricalPage {
                if let id = request.analysisSnapshot { released.withLock { $0.append(id) } }
            } else {
                await gate.wait()
                reply.historicalDirectory = original
            }
            return reply
        }
        let base = own
        let combined = bounded(base, [.init(path: "/r/d", volumeUUID: "d", name: "d", queries: remote,
                                           size: 1300, earliest: nil, lastReading: nil)])
        var lifetime: HistoricalPageLifetime? = HistoricalPageLifetime()
        let page = try await combined.historicalDirectory(directory: "/r", at: start, through: end, lifetime: lifetime)
        let id = try XCTUnwrap(page.analysisID)
        XCTAssertEqual(combined.pages[id]?.uncounted, [.init(name: "d", reason: .unreadable)])
        lifetime = nil
        let cleaned = await eventually { combined.pages[id] == nil }
        XCTAssertTrue(cleaned)
        XCTAssertThrowsError(try base.cache.entry(id, directory: "/r"))
        gate.resume()
        let freed = await eventually { released.withLock { $0 == [token] } }
        XCTAssertTrue(freed)
        XCTAssertNil(combined.pages[id])
    }

    func testSecondaryTimeoutIgnoresLateReplyAndDoesNotBlockHealthyDisk() async throws {
        let slots = DiskReadSlots()
        var late: CheckedContinuation<Int, Never>?
        var healthy = false
        do {
            _ = try await DiskReadBatch<Int>.read(["slow", "ok"], slots: slots, key: { $0 },
                                                  timeout: .milliseconds(100)) { key in
                if key == "ok" { healthy = true; return 42 }
                return await withCheckedContinuation { late = $0 }
            }
            XCTFail("Expected bounded wait")
        } catch ServiceFailure.busy {}
        XCTAssertTrue(healthy)
        late?.resume(returning: 99)
        let result = try await DiskReadBatch<Int>.read([2, 1], slots: slots, key: { String($0) },
                                                       timeout: .seconds(1)) { $0 }
        XCTAssertEqual(result, [2, 1])
    }

    // XCTest constructs the whole suite before running it. Start each fixture
    // on first use so the live service's one-minute window contains its changes.
    private lazy var start = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down) - 5)
    private var end: Date { start + 5 }
    private let all = RapidChangeThreshold(rawValue: 0)!
    private let week: TimeInterval = 604_800

    /// Each file has a size before and after. A folder with the name of a mount point is empty.
    private func queries(_ root: String, files: [String: (UInt64, UInt64)], mounts: [String] = []) -> LocalDirectoryQueries {
        var id: UInt64 = 1
        func item(_ path: String, _ size: UInt64? = nil) -> FileMetadata { id += 1; return DirectoryQueryFixture.item(path, id, size) }
        var records = [item(root)]
        for folder in Set(files.keys.map { PathRules.parentOfNormalizedPath($0)! } + mounts).sorted() where folder != root { records.append(item(folder)) }
        // All disks must change inside the selected interval, even when preparing
        // the queries takes us across a wall-clock second.
        let current = files.sorted { $0.key < $1.key }.map { item($0.key, $0.value.1) }
        let store = IndexStore(rootPath: root, records: records + current)
        let activity = SpaceActivity(root: root, now: start)
        let controller = IndexController(rootPath: root, store: store)
        controller.observeActivity(activity)
        activity.record(files.mapValues { Int64($0.1) - Int64($0.0) }, source: .live, now: start + 2)
        return LocalDirectoryQueries(rootPath: root, controller: controller, activity: activity, stoppedAt: end + 1,
                                     configuredExcludedPaths: [], cache: DirectoryQueryCache())
    }

    private var own: LocalDirectoryQueries {
        queries("/r", files: ["/r/a/file": (500, 100), "/r/c/file": (10, 210)], mounts: ["/r/d"])
    }
    private var disk: LocalDirectoryQueries { queries("/r/d", files: ["/r/d/x/file": (1000, 1300)], mounts: ["/r/d/n"]) }
    /// Mounted inside the other one.
    private var inner: LocalDirectoryQueries { queries("/r/d/n", files: ["/r/d/n/y/file": (2000, 2050)]) }

    private func part(_ queries: LocalDirectoryQueries, size: Int64?, earliest: Date? = nil, lastReading: Date? = nil) -> MergedDirectoryQueries.Disk {
        .init(path: queries.rootPath, volumeUUID: queries.rootPath, name: PathRules.name(of: queries.rootPath), queries: queries,
              size: size, earliest: earliest, lastReading: lastReading)
    }

    private func merged(_ disks: [MergedDirectoryQueries.Disk], connections: [String: [DiskConnection]] = [:]) -> MergedDirectoryQueries {
        MergedDirectoryQueries(own: own, disks: disks, pages: MergedPages()) { connections[$0] ?? [] }
    }

    func testLeavingHistoryReleasesEveryParticipantIncludingNestedDisks() async throws {
        let attached = disk, nested = inner
        let combined = merged([part(attached, size: 1300), part(nested, size: 2050)])
        let root = try XCTUnwrap(combined.own as? LocalDirectoryQueries)
        var lifetime: HistoricalPageLifetime? = HistoricalPageLifetime()
        let page = try await combined.historicalDirectory(directory: "/r", at: start, through: end, lifetime: lifetime)
        let token = try XCTUnwrap(page.analysisID)
        let parts = try XCTUnwrap(combined.pages[token]?.parts)
        let tokens = try [attached, nested].map { try XCTUnwrap(parts[$0.rootPath]?.snapshot) }
        XCTAssertNoThrow(try root.cache.entry(token, directory: "/r"))
        XCTAssertNoThrow(try attached.cache.entry(tokens[0], directory: attached.rootPath))
        XCTAssertNoThrow(try nested.cache.entry(tokens[1], directory: nested.rootPath))
        lifetime = nil
        let released = await eventually { combined.pages[token] == nil }
        XCTAssertTrue(released)
        XCTAssertThrowsError(try root.cache.entry(token, directory: "/r"))
        XCTAssertThrowsError(try attached.cache.entry(tokens[0], directory: attached.rootPath))
        XCTAssertThrowsError(try nested.cache.entry(tokens[1], directory: nested.rootPath))
    }

    func testCurrentResultsAreTheSumOfTheDisks() async throws {
        let merged = merged([part(disk, size: 1300), part(inner, size: 2050)])
        let page = try await merged.rapidPage(directory: "/r", interval: week, threshold: all, direction: .all, depth: .deepest)
        XCTAssertEqual(page.net, -400 + 200 + 300 + 50)
        XCTAssertEqual(page.ordered(by: .init()).rows.map(\.id), ["/r/a", "/r/d/x", "/r/c", "/r/d/n/y"])
        let growth = try await merged.rapidPage(directory: "/r", interval: week, threshold: all, direction: .growth, depth: .deepest)
        XCTAssertEqual(growth.ordered(by: .init()).rows.map(\.id), ["/r/d/x", "/r/c", "/r/d/n/y"])

        let analysis = try await merged.analysisPage(directory: "/r", interval: week, threshold: all, options: .init(), snapshotID: nil)
        XCTAssertEqual([analysis.net, analysis.growth, analysis.shrinkage], [150, 550, -400])
        let top = analysis.rows.filter { $0.level == 0 }
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: top.map { ($0.path, $0.delta) }), ["/r/a": -400, "/r/c": 200, "/r/d": 350])
        XCTAssertEqual(top.first { $0.path == "/r/d" }?.allocated, 3350)

        let found = await merged.activityReport(directory: "/r", interval: week)
        let report = try XCTUnwrap(found)
        XCTAssertEqual(report.net, 150)
        XCTAssertEqual(report.children, ["/r/a": -400, "/r/c": 200, "/r/d": 350])

        let chart = await merged.chartHistory(now: end, directory: "/r")
        XCTAssertEqual(chart?.points.last?.netBytes, 150)
        XCTAssertEqual(chart?.points.reduce(0) { $0 + $1.deltaBytes }, 150)

        // Only the disk that holds the folder answers for it, with the one below it.
        let below = try await merged.rapidPage(directory: "/r/d", interval: week, threshold: all, direction: .all, depth: .deepest)
        XCTAssertEqual(below.net, 350)
        let single = try await merged.rapidPage(directory: "/r/d/x", interval: week, threshold: all, direction: .all, depth: .deepest)
        XCTAssertEqual(single.net, 300)
        let totals = await merged.directoryTotals(at: "/r/d/n/y")
        XCTAssertEqual(totals?.allocatedSize, 2050)
        let states = await merged.activityPaths(["/r/a", "/r/d/x", "/r/d/n/y"], includeHistory: false, interval: week)
        XCTAssertEqual(states.count, 3)
        for state in states.values { guard case .indexed = state else { return XCTFail("Not found on its disk") } }
    }

    func testDiskThatDoesNotCountNowIsLeftOut() async throws {
        let merged = merged([part(disk, size: 1300), part(inner, size: nil)])
        let page = try await merged.rapidPage(directory: "/r", interval: week, threshold: all, direction: .all, depth: .deepest)
        XCTAssertEqual(page.net, 100)
        let analysis = try await merged.analysisPage(directory: "/r", interval: week, threshold: all, options: .init(), snapshotID: nil)
        XCTAssertEqual(analysis.net, 100)
        XCTAssertFalse(analysis.rows.contains { $0.path == "/r/d/n" })
    }

    func testSiblingVolumesShareOneAncestorAcrossLiveAndHistoricalViews() async throws {
        let root = queries("/", files: ["/Volumes/local": (200, 100), "/Users/file": (100, 200)],
                           mounts: ["/Volumes/A", "/Volumes/B"])
        let first = queries("/Volumes/A", files: ["/Volumes/A/inside/file": (100, 350)])
        let second = queries("/Volumes/B", files: ["/Volumes/B/photos/file": (300, 400)])
        let merged = MergedDirectoryQueries(own: root, disks: [part(first, size: 350), part(second, size: 400)],
                                           pages: MergedPages(), connections: { _ in [] })
        let report = await merged.activityReport(directory: "/", interval: week)
        XCTAssertEqual(report?.children, ["/Volumes": 250, "/Users": 100])
        let totals = await merged.directoryTotals(at: "/Volumes")
        XCTAssertEqual(totals?.allocatedSize, 850)
        let page = try await merged.historicalDirectory(directory: "/", at: start, through: end)
        XCTAssertEqual(page.children.map(\.path), ["/Volumes", "/Users"])
        XCTAssertEqual(page.children.map(\.estimatedBytes), [850, 200])
        XCTAssertEqual(page.change?.children, report?.children)
        let snapshot = try XCTUnwrap(page.analysisID)
        for id in [nil, snapshot] {
            let tree = try await merged.analysisPage(directory: "/", interval: week, threshold: all, options: .init(), snapshotID: id)
            let branches = tree.rows.filter { $0.kind == .folder }
            XCTAssertEqual(branches.filter { $0.path == "/Volumes" }.count, 1)
            XCTAssertEqual(branches.first { $0.path == "/Volumes" }?.delta, 250)
            XCTAssertEqual(branches.first { $0.path == "/Volumes" }?.allocated, 850)
            XCTAssertEqual(branches.filter { $0.level == 1 }.map(\.path).sorted(), ["/Volumes/A", "/Volumes/B"])
            var options = AnalysisOptions()
            options.expansion = .top
            let closed = try await merged.analysisPage(directory: "/", interval: week, threshold: all, options: options, snapshotID: id)
            XCTAssertTrue(closed.rows.allSatisfy { $0.level == 0 })
            let volumes = try XCTUnwrap(closed.rows.first { $0.path == "/Volumes" })
            XCTAssertEqual(volumes.expanded, false)
            options.toggled.insert(volumes.id)
            let opened = try await merged.analysisPage(directory: "/", interval: week, threshold: all, options: options, snapshotID: id)
            XCTAssertEqual(opened.rows.filter { $0.kind == .folder && $0.level == 1 }.map(\.path).sorted(), ["/Volumes/A", "/Volumes/B"])
        }
        for (level, expected) in [(RapidDepth.one, ["/Volumes": Int64(250)]),
                                  (.two, ["/Volumes/A": 250, "/Volumes/B": 100]),
                                  (.three, ["/Volumes/A/inside": 250, "/Volumes/B/photos": 100])] {
            let live = try await merged.rapidPage(directory: "/", interval: week, threshold: all, direction: .growth, depth: level)
            let historical = try await merged.historicalRapid(directory: "/", snapshotID: snapshot, interval: week,
                                                               threshold: all, direction: .growth, depth: level)
            let changes = expected.merging(["/Users": 100]) { first, _ in first }
            XCTAssertEqual(live.changes, changes)
            XCTAssertEqual(historical.mapValues(\.delta), changes)
            XCTAssertEqual(live.net, 350)
            if level == .one {
                XCTAssertEqual(live.rows.first { $0.id == "/Volumes" }?.displayAllocatedSize, 850)
                XCTAssertEqual(historical["/Volumes"]?.bytes, 850)
            }
        }
    }

    func testAQuietVolumeStillCountsTowardItsParentsSizeInTheChangeTree() async throws {
        let local = queries("/", files: ["/Volumes/local": (20, 20)], mounts: ["/Volumes/A", "/Volumes/B"])
        let quiet = queries("/Volumes/A", files: ["/Volumes/A/file": (900, 900)])
        let active = queries("/Volumes/B", files: ["/Volumes/B/file": (50, 80)])
        let disks = [part(quiet, size: 900), part(active, size: 80)]
        for order in [disks, Array(disks.reversed())] {
            let merged = MergedDirectoryQueries(own: local, disks: order, pages: MergedPages(), connections: { _ in [] })
            let history = try await merged.historicalDirectory(directory: "/", at: start, through: end)
            for id in [nil, try XCTUnwrap(history.analysisID)] {
                let page = try await merged.analysisPage(directory: "/", interval: week, threshold: all,
                                                         options: .init(direction: .growth), snapshotID: id)
                let parent = try XCTUnwrap(page.rows.first { $0.path == "/Volumes" })
                XCTAssertEqual(parent.allocated, 1_000)
                XCTAssertEqual(parent.delta, 30)
                XCTAssertFalse(page.rows.contains { $0.path == "/Volumes/A" })
            }
        }
    }

    func testSizesAndChangesAtAPastTime() async throws {
        let merged = merged([part(disk, size: 1300), part(inner, size: 2050)])
        let before = try await merged.historicalDirectory(directory: "/r", at: start, through: nil)
        XCTAssertEqual(before.directory.estimatedBytes, 510 + 1000 + 2000)
        XCTAssertEqual(before.children.map(\.path), ["/r/d", "/r/a", "/r/c"])
        XCTAssertEqual(before.children.map(\.estimatedBytes), [3000, 500, 10])

        let page = try await merged.historicalDirectory(directory: "/r", at: start, through: end)
        XCTAssertEqual(page.directory.estimatedBytes, 310 + 1300 + 2050)
        XCTAssertEqual(page.change?.net, 150)
        XCTAssertEqual(page.change?.children, ["/r/a": -400, "/r/c": 200, "/r/d": 350])
        let id = try XCTUnwrap(page.analysisID)
        XCTAssertEqual(merged.pages[id]?.uncounted, [])
        let rapid = try await merged.historicalRapid(directory: "/r", snapshotID: id, interval: week, threshold: all, direction: .all, depth: .deepest)
        XCTAssertEqual(rapid.mapValues(\.delta), ["/r/a": -400, "/r/c": 200, "/r/d/x": 300, "/r/d/n/y": 50])
        let tree = try await merged.analysisPage(directory: "/r", interval: week, threshold: all, options: .init(), snapshotID: id)
        XCTAssertEqual(tree.net, 150)
        XCTAssertEqual(tree.rows.first { $0.path == "/r/d/n" && $0.level == 1 }?.allocated, 2050)
    }

    func testDiskWithoutAKnownSizeIsNamedAndNotCounted() async throws {
        let late = part(disk, size: 1300, earliest: end - 1)
        let watched = DiskConnection(event: .disconnected, time: start - 60, path: "/r/d/n", name: "n")
        let returned = DiskConnection(event: .connected, time: end, path: "/r/d/n", name: "n")
        let merged = merged([late, part(inner, size: 2050)], connections: ["/r/d/n": [watched, returned]])
        let page = try await merged.historicalDirectory(directory: "/r", at: start, through: nil)
        XCTAssertEqual(page.directory.estimatedBytes, 510)
        XCTAssertEqual(page.children.filter { $0.estimatedBytes == nil }.map(\.path).sorted(), ["/r/d"])
        let id = try XCTUnwrap(page.analysisID)
        XCTAssertEqual(merged.pages[id]?.uncounted, [.init(name: "d", reason: .notMonitoredYet), .init(name: "n", reason: .notConnectedThen)])
        let local = try await merged.own.historicalDirectory(directory: "/r", at: start, through: nil)
        XCTAssertEqual(page.change?.net, local.change?.net)
        XCTAssertEqual(page.change?.children, local.change?.children)
        XCTAssertEqual(page.change?.unknownChildren, Set(["/r/d"]))
        let rapid = try await merged.historicalRapid(directory: "/r", snapshotID: id, interval: week,
                                                     threshold: all, direction: .all, depth: .deepest)
        XCTAssertFalse(rapid.keys.contains { $0.hasPrefix("/r/d") })
        let tree = try await merged.analysisPage(directory: "/r", interval: week, threshold: all, options: .init(), snapshotID: id)
        XCTAssertEqual(tree.net, local.change?.net)
        XCTAssertFalse(tree.rows.contains { $0.path.hasPrefix("/r/d") })
        XCTAssertEqual(UncountedDisk.note(try XCTUnwrap(merged.pages[id]).uncounted, in: .simplifiedChinese),
                       "未计入：d（那时还没开始监控）、n（那时没接上）")
    }

    func testRangeEndingWhileAwayExcludesChangesAndSnapshots() async throws {
        let left = DiskConnection(event: .disconnected, time: end - 0.2, path: "/r/d", name: "d")
        let combined = merged([part(disk, size: nil)], connections: ["/r/d": [left]])
        let page = try await combined.historicalDirectory(directory: "/r", at: start, through: end)
        XCTAssertEqual(page.directory.estimatedBytes, 310)
        XCTAssertEqual(page.change?.net, -200)
        XCTAssertNil(page.change?.children["/r/d"])
        XCTAssertEqual(page.change?.coverage.incomplete, true)
        let id = try XCTUnwrap(page.analysisID)
        XCTAssertEqual(combined.pages[id]?.parts.count, 0)
        XCTAssertEqual(combined.pages[id]?.uncounted.first?.reason, .notConnectedThen)
        let tree = try await combined.analysisPage(directory: "/r", interval: week, threshold: all, options: .init(), snapshotID: id)
        XCTAssertEqual(tree.net, -200)
        let rapid = try await combined.historicalRapid(directory: "/r", snapshotID: id, interval: week,
                                                      threshold: all, direction: .all, depth: .deepest)
        XCTAssertEqual(rapid.mapValues(\.delta), ["/r/a": -400, "/r/c": 200])
    }

    func testFormerMountPointKeepsTheContainingDisksFiles() async throws {
        let base = queries("/r", files: ["/r/d/local": (500, 750)])
        let left = DiskConnection(event: .disconnected, time: start - 1, path: "/r/d", name: "d")
        let query = MergedDirectoryQueries(own: base, disks: [part(disk, size: nil)], pages: MergedPages()) { _ in [left] }
        let live = await query.directoryTotals(at: "/r/d")
        XCTAssertEqual(live?.allocatedSize, 750)
        let page = try await query.historicalDirectory(directory: "/r", at: start, through: nil)
        XCTAssertEqual(page.directory.estimatedBytes, 500)
        XCTAssertEqual(page.children.map(\.estimatedBytes), [500])
        XCTAssertEqual(query.pages[page.analysisID]?.uncounted.first?.reason, .notConnectedThen)
        let range = try await query.historicalDirectory(directory: "/r", at: start, through: end)
        XCTAssertEqual(range.children.map(\.estimatedBytes), [750])
        XCTAssertEqual(range.change?.children["/r/d"], 250)
        XCTAssertEqual(range.change?.net, 250)
    }

    func testReplacementAtSameMountPointUsesOnlyTheMatchingSnapshots() async throws {
        let old = MergedDirectoryQueries.Disk(path: "/r/d", volumeUUID: "old", name: "previous", queries: disk,
                                              size: nil, earliest: nil, lastReading: start - 60)
        for disks in [[part(disk, size: 1300), old], [old, part(disk, size: 1300)]] {
            let combined = merged(disks)
            let page = try await combined.historicalDirectory(directory: "/r", at: start, through: end)
            XCTAssertEqual(page.children.filter { $0.path == "/r/d" }.map(\.estimatedBytes), [1300])
            XCTAssertEqual(page.directory.estimatedBytes, 1610)
            let id = try XCTUnwrap(page.analysisID)
            let tree = try await combined.analysisPage(directory: "/r", interval: week, threshold: all, options: .init(), snapshotID: id)
            XCTAssertEqual(tree.net, 100)
            XCTAssertEqual(combined.pages[id]?.uncounted, [.init(name: "previous", reason: .notConnectedThen)])
        }
    }

    func testReadingQualityFollowsOwnerAtSelectionAndSurvivesLiveUpdates() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("quality-\(UUID())")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        func source(_ name: String, id: String, path: String) -> DiskReading {
            let diagnostics = VolumeDiagnostics(url: base.appendingPathComponent(name + ".jsonl"),
                                                historyDirectory: base.appendingPathComponent(name),
                                                mountPath: path, volumeUUID: id)
            let model = IndexViewModel(snapshotURL: base.appendingPathComponent(name + ".shidx"))
            model.rootPath = path
            return DiskReading(name: name, path: path, volumeUUID: id, history: VolumeHistoryModel(diagnostics: diagnostics),
                               included: nil, model: model)
        }
        let primary = source("Primary", id: "root", path: "/r")
        let current = source("Current", id: "/r/d", path: "/r/d")
        let former = source("Former", id: "old", path: "/r/d")
        let old = MergedDirectoryQueries.Disk(path: "/r/d", volumeUUID: "old", name: "Former", queries: disk,
                                              size: nil, earliest: nil, lastReading: start - 60)
        let combined = merged([part(disk, size: 1300), old])
        var pending = MonitoringStatus()
        pending.pendingVerificationSince = end
        former.model?.publishCoverageStatus(pending)
        let query = TimelineQuery(queries: combined, readVolume: { _, _ in
            current.model?.publishCoverageStatus(MonitoringStatus())
            return nil
        }, disks: [primary, former, current], diskOnly: false, interval: 60, liveDirectory: "/r", now: end,
                                  filters: nil, previous: nil)
        for selection in [TimelineSelection.point(start), .range(start...end)] {
            current.model?.publishCoverageStatus(pending)
            let request = TimelineRequest(selection: selection, directory: "/r", identity: [], source: .directory)
            let result = await query.load(request)
            let quality = try XCTUnwrap(result.quality)
            XCTAssertNil(current.model?.pendingVerificationSince)
            XCTAssertEqual(quality.notices.filter { $0.issue == .anchorPending }.map(\.source), ["Current"])
            XCTAssertEqual(quality.notices.filter { $0.issue == .omitted }.map(\.source), ["Former"])
            let fresh = await query.load(request)
            XCTAssertFalse(fresh.quality?.notices.contains { $0.issue == .anchorPending } ?? true)
            XCTAssertEqual(result.quality, quality)
        }
    }

    func testMissingDiskNeverReturnsAPartialRapidOrAnalysisPage() async throws {
        let unavailable = RemoteDirectoryQueries(id: UUID(), rootPath: "/r/d") { _ in throw ServiceFailure.busy }
        let combined = merged([.init(path: "/r/d", volumeUUID: "a", name: "A", queries: unavailable, size: 10,
                                     earliest: nil, lastReading: nil)])
        let page = try await combined.historicalDirectory(directory: "/r", at: start, through: end)
        let id = try XCTUnwrap(page.analysisID)
        XCTAssertEqual(combined.pages[id]?.uncounted, [.init(name: "A", reason: .unreadable)])
        for snapshot in [nil, id] {
            do {
                _ = try await combined.analysisPage(directory: "/r", interval: week, threshold: all, options: .init(), snapshotID: snapshot)
                XCTFail("A partial tree was presented")
            } catch ServiceFailure.busy {}
        }
        do {
            _ = try await combined.rapidPage(directory: "/r", interval: week, threshold: all, direction: .all, depth: .deepest)
            XCTFail("A partial page was presented")
        } catch ServiceFailure.busy {}
        do {
            _ = try await combined.historicalRapid(directory: "/r", snapshotID: id, interval: week, threshold: all,
                                                   direction: .all, depth: .deepest)
            XCTFail("A partial historical page was presented")
        } catch ServiceFailure.busy {}
    }

    func testMergedRemoteQueriesUseEachLocationsOwnSnapshot() async throws {
        func remote(_ local: LocalDirectoryQueries) -> RemoteDirectoryQueries {
            RemoteDirectoryQueries(id: UUID(), rootPath: local.rootPath) { [root = local.rootPath] request in
                var reply = DailyResponse()
                reply.root = root
                let result = try await local.answer(request, response: reply, calibrate: { _ in }, clear: {})
                return try JSONDecoder().decode(DailyResponse.self, from: JSONEncoder().encode(result))
            }
        }
        let main = remote(own), other = remote(disk)
        let combined = MergedDirectoryQueries(own: main, disks: [.init(path: "/r/d", volumeUUID: "a", name: "A", queries: other,
                                                                       size: 1300, earliest: nil, lastReading: nil)],
                                              pages: MergedPages(), connections: { _ in [] })
        let page = try await combined.historicalDirectory(directory: "/r", at: start, through: end)
        XCTAssertEqual(page.change?.net, 100)
        XCTAssertEqual(page.directory.estimatedBytes, 1610)
        let tree = try await combined.analysisPage(directory: "/r", interval: week, threshold: all, options: .init(),
                                                   snapshotID: XCTUnwrap(page.analysisID))
        XCTAssertEqual(tree.net, 100)
        let rapid = try await combined.rapidPage(directory: "/r", interval: week, threshold: all, direction: .all, depth: .deepest)
        XCTAssertEqual(rapid.net, 100)
        let summary = await combined.activityReport(directory: "/r", interval: week)
        XCTAssertEqual(summary?.net, 100)
    }

    func testServiceBrowserUsesTheRightOwnerWithoutChangingEitherLocation() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let requestLog = OSAllocatedUnfairLock(initialState: [DailyRequest]())
        func client(_ local: LocalDirectoryQueries, preferences: LocationViewPreferences = .init()) -> IndexViewModel {
            let id = UUID(), session = UUID()
            let model = IndexViewModel(snapshotURL: base.appendingPathComponent(id.uuidString), viewPreferences: preferences)
            model.rootPath = local.rootPath
            model.backgroundID = id
            model.send = { [root = local.rootPath] request in
                guard request.id == id else { throw ServiceFailure.invalid }
                requestLog.withLock { $0.append(request) }
                let reply = DailyResponse(session: session, root: root)
                let page = try await local.answer(request, response: reply, calibrate: { _ in }, clear: {})
                return try JSONDecoder().decode(DailyResponse.self, from: JSONEncoder().encode(page))
            }
            model.confirmLargeDirectory = { _, _ in true }
            return model
        }
        let parent = client(own), drive = client(disk), nested = client(inner)
        let mounts = ["/r/d": drive, "/r/d/n": nested]
        defer { for m in [parent, drive, nested] { m.prepareForTermination() } }
        for model in [drive, nested, parent] {
            model.startMonitoring()
            await model.waitForContent()
        }
        parent.setBrowseMounts(mounts)
        let ownTotals = parent.totals, records = parent.recordsCount
        XCTAssertNotEqual(ownTotals, drive.totals)
        drive.openDirectory("/r/d/x")
        await drive.waitForContent()
        let savedView = drive.viewPreferences
        drive.setWindowVisible(false)
        nested.setWindowVisible(false)
        parent.openDirectory("/r/d")
        await parent.waitForContent()
        XCTAssertEqual(parent.currentDirectoryPath, "/r/d")
        XCTAssertEqual(parent.currentDirectoryTotals, drive.totals)
        XCTAssertEqual(Set(parent.results.map(\.id)), ["/r/d/x", "/r/d/n"])
        XCTAssertEqual(parent.directoryChanges["/r/d/x"], 300)
        XCTAssertEqual(parent.totals, ownTotals)
        XCTAssertEqual(parent.recordsCount, records)
        XCTAssertEqual(parent.previousDirectoryPath, "/r")
        parent.openDirectory("/r/d/n")
        await parent.waitForContent()
        XCTAssertEqual(parent.currentDirectoryTotals, nested.totals)
        XCTAssertEqual(parent.results.map(\.id), ["/r/d/n/y"])
        let prepared = await parent.prepareSwipe(to: "/r/d/n/y")
        parent.openPreparedDirectory(try XCTUnwrap(prepared))
        await parent.waitForContent()
        XCTAssertEqual(parent.results.map(\.id), ["/r/d/n/y/file"])
        XCTAssertEqual(parent.currentDirectoryPath, "/r/d/n/y")
        XCTAssertEqual(parent.viewPreferences.directoryPath, "/r/d/n/y")
        XCTAssertEqual(drive.viewPreferences, savedView)
        XCTAssertEqual(nested.currentDirectoryPath, "/r/d/n")
        let restored = client(own, preferences: parent.viewPreferences)
        defer { restored.prepareForTermination() }
        restored.setBrowseMounts(mounts)
        restored.startMonitoring(restoringDirectory: true)
        await restored.waitForContent()
        XCTAssertEqual(restored.currentDirectoryPath, parent.currentDirectoryPath)
        XCTAssertEqual(restored.results, parent.results)
        XCTAssertEqual(restored.totals, ownTotals)
        XCTAssertEqual(restored.previousDirectoryPath, "/r/d/n")
        restored.goBack()
        await restored.waitForContent()
        XCTAssertEqual(restored.currentDirectoryPath, "/r/d/n")
        restored.goToParent()
        await restored.waitForContent()
        XCTAssertEqual(restored.currentDirectoryPath, "/r/d")
        restored.goToParent()
        await restored.waitForContent()
        XCTAssertEqual(restored.currentDirectoryPath, "/r")
        XCTAssertEqual(restored.currentDirectoryTotals, ownTotals)
        XCTAssertEqual(drive.viewPreferences, savedView)
        let parentID = parent.backgroundID
        XCTAssertFalse(requestLog.withLock { requests in requests.contains {
            $0.op == .page && $0.visible && $0.directory?.hasPrefix("/r/d/") == true && $0.id == parentID
        } })
    }

    func testTrendCombinesAsynchronousReadingsAndMarksMissingTime() throws {
        let first = ActivityTrend(from: start, through: end - 1, resolution: 1,
                                  points: [.init(date: start + 2, deltaBytes: 100, netBytes: 100)], gaps: [])
        let second = ActivityTrend(from: start, through: end, resolution: 1,
                                   points: [.init(date: start + 2, deltaBytes: -60, netBytes: -60),
                                            .init(date: end, deltaBytes: 50, netBytes: -10)], gaps: [(end - 3)..<(end - 1)])
        let combined = try XCTUnwrap(ActivityTrend.sum([(first, start), (second, start)], missingSince: end - 2))
        XCTAssertEqual(combined.points.map(\.date), [start + 2, end])
        XCTAssertEqual(combined.points.map(\.netBytes), [40, 90])
        XCTAssertEqual(combined.gaps, [(end - 3)..<end])
        let away = try XCTUnwrap(ActivityTrend.sum([(first, start)], missingSince: end - 3))
        XCTAssertEqual(away.points, first.points)
        XCTAssertEqual(away.gaps, [(end - 3)..<(end - 1)])
    }

    func testWhyASizeIsNotKnown() async throws {
        let page = try await disk.historicalDirectory(directory: "/r/d", at: start, through: nil)
        func reason(_ page: HistoricalDirectoryPage?, earliest: Date? = nil, last: Date? = nil, _ log: [DiskConnection] = []) -> UncountedReason? {
            MergedDirectoryQueries.reason(page, at: start, earliest: earliest, lastReading: last, connections: log)
        }
        XCTAssertNil(reason(page))
        XCTAssertEqual(reason(nil), .unreadable)
        XCTAssertEqual(reason(page, earliest: start + 1), .notMonitoredYet)
        XCTAssertEqual(reason(page, last: start - 1), .notConnectedThen)
        XCTAssertNil(reason(page, last: start))
        var gap = page
        gap.estimateInterrupted = true
        XCTAssertEqual(reason(gap), .interrupted)

        // Nobody knows when it left during the gap before the record.
        let left = DiskConnection(event: .disconnected, time: start + 60, since: start - 60, path: "/r/d", name: "d")
        XCTAssertNil(DiskConnection.wasConnected(in: [left], at: start))
        XCTAssertEqual(DiskConnection.wasConnected(in: [left], at: start + 61), false)
        XCTAssertNil(DiskConnection.wasConnected(in: [], at: start))
        let first = DiskConnection(event: .connected, time: start + 60, isFirstSight: true, path: "/r/d", name: "d")
        XCTAssertNil(DiskConnection.wasConnected(in: [first], at: start))
    }

    func testChoiceIsStoredWithTheLocation() throws {
        let current = try JSONEncoder().encode(LocationViewPreferences())
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: current) as? [String: Any])
        old.removeValue(forKey: "includesOtherDisks")
        var preferences = try JSONDecoder().decode(LocationViewPreferences.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertFalse(preferences.includesOtherDisks)
        preferences.includesOtherDisks = true
        XCTAssertTrue(try JSONDecoder().decode(LocationViewPreferences.self, from: JSONEncoder().encode(preferences)).includesOtherDisks)
    }
}

/// A location with two disks below it, compared with scans of each.
@MainActor
final class MergedDiskTests: DiskImageTestCase {
    private var other: String { base.path + "/copy" }

    private func catalog(_ present: OSAllocatedUnfairLock<Set<String>>) throws -> MonitoringCatalog {
        let disks = try [(disk, "FIRST"), (other, "SECOND")].map { path, name in
            MountedDisk(path: path, name: name, volumeUUID: try XCTUnwrap(RootIdentity.read(path)?.volumeUUID?.uuidString))
        }
        return MonitoringCatalog(settingsURL: settings, migrateLegacyDefaults: false, diskAccessProbe: { .granted },
                                 recheckDelay: .milliseconds(5), mountedDisks: {
            [.startup] + present.withLock { names in disks.filter { names.contains($0.name ?? "") } }
        }, allowsDiskImages: true)
    }

    private func matches(_ text: String) throws -> [String] {
        try [base.path, disk, other].flatMap { try DirectoryScanner().scan(root: $0).records }
            .map(\.path).filter { PathRules.name(of: $0).contains(text) }.sorted()
    }

    func testPageCountsTheDisksBelowTheFolder() async throws {
        for name in ["first", "second"] { try create(name) }
        try attach("first")
        try attach("second", at: "copy")
        try write("photos/inside", bytes: 500_000)
        try write("inside", bytes: 700_000, on: "copy")
        try write("needle-own", bytes: 200_000, on: "folder")
        for index in 0..<105 { try write("many/needle-\(1000 + index)", bytes: 1) }
        try write("needle-two", bytes: 1, on: "copy")
        let present = OSAllocatedUnfairLock(initialState: Set(["FIRST", "SECOND"]))
        let catalog = try catalog(present)
        // A folder of a disk has data of its own from before.
        _ = try catalog.addLocation(path: disk + "/photos")
        let choices = LocationDiskOptions.monitoring(try XCTUnwrap(RootIdentity.read(disk)?.volumeUUID?.uuidString),
                                                     try XCTUnwrap(RootIdentity.read(other)?.volumeUUID?.uuidString))
        let id = try catalog.addLocation(path: base.path, diskOptions: choices)
        let monitoring = await catalog.startFolderMonitoring()
        XCTAssertTrue(monitoring)
        catalog.select(id)
        let outer = try XCTUnwrap(catalog.model(for: id))
        outer.setWindowVisible(true)
        var counting: DiskScope {
            catalog.counting(catalog.disks(of: catalog.fileLocations.first { $0.id == id }!, at: base.path).others, model: outer)
        }
        func expected(_ roots: [String]) throws -> DirectoryTotals {
            try roots.reduce(.zero) { total, root in
                // Match the app's exclusion of its own settings, logs and indexes.
                let scanner = DirectoryScanner(excludedPaths: [settings.deletingLastPathComponent().path])
                let scan = try scanner.scan(root: root)
                return total + (try XCTUnwrap(IndexStore(rootPath: root, records: scan.records).totals(at: root)))
            }
        }
        XCTAssertTrue(counting.isOffered)
        XCTAssertFalse(counting.isMerged, "One disk is the default")
        XCTAssertEqual(counting.mergeable.map(\.path).sorted(), [other, disk].sorted())
        outer.includesOtherDisks = true
        var whole = try expected([base.path, disk, other])
        let ready = await eventually { outer.canStopMonitoring && counting.uncounted.isEmpty && counting.totals(outer.currentDirectoryTotals) == whole }
        XCTAssertTrue(ready, "\(String(describing: counting.totals(outer.currentDirectoryTotals))) \(whole) \(counting.uncounted)")
        XCTAssertEqual(outer.currentDirectoryTotals, try expected([base.path]))

        try write("change", bytes: 300_000)
        try write("change", bytes: 400_000, on: "copy")
        try write("change", bytes: 100_000, on: "folder")
        catalog.summarize(counting.mergeable, as: ChangeSummary(interval: outer.changeInterval, byPath: outer.changesByPath, merged: true))
        func recorded() -> Int64 {
            ([(outer, base.path)] + counting.mergeable.compactMap { reading in reading.model.map { ($0, reading.path) } })
                .reduce(0) { $0 + ($1.0.activity?.report(directory: $1.1, interval: outer.changeInterval.seconds).net ?? 0) }
        }
        let changed = await eventually { recorded() >= 800_000 && counting.changeAvailable && counting.change == recorded() }
        XCTAssertTrue(changed, "\(counting.change) \(recorded())")
        XCTAssertEqual(counting.trend?.points.last?.netBytes, counting.change)
        whole = try expected([base.path, disk, other])
        let updated = await eventually { counting.totals(outer.currentDirectoryTotals) == whole }
        XCTAssertTrue(updated)
        let rows = counting.rows(outer.results)
        XCTAssertEqual(rows.filter { $0.id == disk || $0.id == other }.count, 2)
        XCTAssertEqual(rows.reduce(0) { $0 + $1.displayAllocatedSize }, whole.allocatedSize)

        for measure in AllocationMeasure.allCases {
            let distribution = SpaceMapSummary(rows: rows, minimumAllocated: 0, measure: measure)
            let displayed = distribution.leading.reduce(distribution.otherAllocated) { $0 + measure.bytes($1) }
            XCTAssertEqual(displayed, measure.bytes(whole))
        }
        let expectedRate = outer.directoryRatePerSecond + counting.counted.reduce(0) { $0 + ($1.model?.diskSummary?.rate ?? 0) }
        XCTAssertEqual(counting.rate, expectedRate, accuracy: 0.001)
        XCTAssertGreaterThan(counting.rate, outer.directoryRatePerSecond)

        // A historical breadcrumb doesn't move the live directory.
        outer.openDirectory(base.path + "/folder")
        let entered = await eventually { outer.currentDirectoryPath == self.base.path + "/folder" }
        XCTAssertTrue(entered)
        XCTAssertFalse(catalog.pageDisks(for: outer, at: outer.currentDirectoryPath).counting.isOffered)
        let root = catalog.pageDisks(for: outer, at: base.path)
        XCTAssertTrue(root.counting.isMerged)
        XCTAssertEqual(root.counting.counted.count, 2)
        let nested = catalog.pageDisks(for: outer, at: disk + "/photos")
        XCTAssertEqual(nested.own.name, "FIRST")
        XCTAssertFalse(nested.counting.isOffered)
        let historicalTotals = await nested.counting.queries.directoryTotals(at: disk + "/photos")
        XCTAssertEqual(historicalTotals, try totals(at: disk + "/photos"))
        outer.openDirectory(base.path)
        let returned = await eventually { outer.currentDirectoryPath == self.base.path && outer.results.contains { $0.id == self.disk } }
        XCTAssertTrue(returned)
        // Switching only adds differently.
        let controllers = counting.mergeable.map { $0.model?.controller.map(ObjectIdentifier.init) }, change = recorded()
        for _ in 0..<20 { outer.includesOtherDisks.toggle() }
        XCTAssertEqual(counting.mergeable.map { $0.model?.controller.map(ObjectIdentifier.init) }, controllers)
        XCTAssertEqual(recorded(), change)
        XCTAssertFalse(counting.mergeable.contains { $0.model?.isScanningFirstIndex == true })

        // All matches of the three, although one of them has more than fit.
        outer.query = "needle"
        outer.refresh()
        let search = DiskSearch()
        let request = try XCTUnwrap(DiskSearch.request(counting)), scope = counting
        let following = Task { await search.follow(request, counting: scope) }
        let found = await eventually { !outer.isLoading && outer.results.count == 1 && search.results.count == 101 }
        XCTAssertTrue(found, "\(outer.results.count) \(search.results.count)")
        XCTAssertTrue(search.isLimited)
        let paths = outer.tableResults(adding: search.results).map(\.metadata.path).sorted(), every = try matches("needle")
        XCTAssertEqual(every.count, 107)
        XCTAssertEqual(paths, Array(every.prefix(100)))
        XCTAssertEqual(Set(search.highlights.keys), Set(search.results.map(\.id)))
        following.cancel()
        outer.query = ""
        outer.refresh()

        // A disk that is away is named and no longer counts.
        try detach("copy")
        present.withLock { _ = $0.remove("SECOND") }
        catalog.refreshMountedDisks()
        let rest = try expected([base.path, disk])
        let away = await eventually { counting.totals(outer.currentDirectoryTotals) == rest }
        XCTAssertTrue(away, "\(String(describing: counting.totals(outer.currentDirectoryTotals))) \(rest)")
        XCTAssertEqual(counting.uncounted, [.init(name: "SECOND", reason: .notConnected)])
        let second = try XCTUnwrap(counting.mergeable.first { $0.path == other })
        let log = await counting.connections(second.volumeUUID)
        XCTAssertEqual(log.last?.event, .disconnected)
        try attach("second", at: "copy")
        present.withLock { _ = $0.insert("SECOND") }
        catalog.refreshMountedDisks()
        let back = await eventually { counting.uncounted.isEmpty && counting.totals(outer.currentDirectoryTotals)?.allocatedSize ?? 0 >= whole.allocatedSize }
        XCTAssertTrue(back)

        // Clearing a different index must invalidate a historical breadcrumb inside it.
        let previous = catalog.pageDisks(for: outer, at: disk + "/photos")
        let owner = try XCTUnwrap(previous.counting.holder)
        let previousIdentity = previous.identity
        let oldPage = try await previous.counting.queries.historicalDirectory(directory: disk + "/photos", at: Date() - 2, through: nil)
        let oldID = try XCTUnwrap(oldPage.analysisID)
        owner.clearChangeHistory()
        let refreshed = catalog.pageDisks(for: outer, at: disk + "/photos")
        XCTAssertNotEqual(refreshed.identity, previousIdentity)
        do {
            _ = try await refreshed.counting.queries.analysisPage(directory: disk + "/photos", interval: 60, threshold: .mb500,
                                                                options: .init(), snapshotID: oldID)
            XCTFail("A cleared snapshot still answered")
        } catch ServiceFailure.busy {}

        // A deep link goes straight to its folder in the original browser.
        let locationsBefore = catalog.fileLocations.map(\.id)
        outer.openDirectory(disk + "/photos")
        await outer.waitForContent()
        XCTAssertTrue(catalog.currentModel === outer)
        XCTAssertEqual(outer.currentDirectoryPath, disk + "/photos")
        XCTAssertEqual(outer.results.map(\.id), [disk + "/photos/inside"])
        XCTAssertEqual(catalog.fileLocations.map(\.id), locationsBefore)
        XCTAssertEqual(catalog.selectedID, id)
        outer.goToParent()
        await outer.waitForContent()
        XCTAssertEqual(outer.currentDirectoryPath, disk)
        outer.goToParent()
        await outer.waitForContent()
        XCTAssertEqual(outer.currentDirectoryPath, base.path)
        try await close(catalog)
        // Compare the persisted bytes while no running monitor can legitimately append new events.
        let next = self.catalog()
        let restored = try XCTUnwrap(next.model(for: id))
        XCTAssertTrue(restored.includesOtherDisks)
        for other in next.fileLocations where other.id != id {
            XCTAssertFalse(try XCTUnwrap(next.model(for: other.id)).includesOtherDisks)
        }
        let locations = settings.deletingLastPathComponent().appendingPathComponent("locations")
        func savedHistory() throws -> [String: Data] {
            let files = try XCTUnwrap(FileManager.default.enumerator(at: locations, includingPropertiesForKeys: [.isRegularFileKey]))
            var result = [String: Data]()
            for case let url as URL in files where url.path.contains(".activity.json") {
                if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                    result[url.path] = try Data(contentsOf: url)
                }
            }
            return result
        }
        let saved = try savedHistory()
        XCTAssertFalse(saved.isEmpty)
        for _ in 0..<20 { restored.includesOtherDisks.toggle() }
        try await close(next)
        XCTAssertTrue(try savedHistory() == saved, "Changing the display rewrote a history file")
    }
}
