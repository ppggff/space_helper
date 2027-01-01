import XCTest
@testable import SpaceHelperApp
@testable import SpaceHelperCore
@testable import SpaceHelperEngine

@MainActor
final class DiskCurveTests: XCTestCase {
    private var folder: URL!
    private let gigabyte: Int64 = 1_000_000_000
    /// A whole minute, recent enough to be kept.
    private let now = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 / 60).rounded(.down) * 60)

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("disk-curves-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try FileManager.default.removeItem(at: folder) }

    private func history(_ name: String) -> URL { folder.appendingPathComponent(name) }

    /// Used bytes by seconds before now, of a disk with 1 TB.
    @discardableResult private func record(_ samples: [(ago: TimeInterval, used: Int64)], in name: String) throws -> VolumeHistory {
        let result = VolumeHistory(directory: history(name), retentionDays: 30, now: now)
        for sample in samples {
            result.record(VolumeCapacitySample(date: now - sample.ago, available: 1000 * gigabyte - sample.used,
                                               used: ["/Volumes/" + name: sample.used], capacity: 1000 * gigabyte))
        }
        try result.commit()
        return result
    }

    private func reading(_ name: String, away: Bool = false, included: Bool = true, exception: IncludedDisk.Exception? = nil) -> DiskReading {
        let diagnostics = VolumeDiagnostics(url: folder.appendingPathComponent(name + ".jsonl"), historyDirectory: history(name),
                                            mountPath: "/Volumes/" + name, volumeUUID: name)
        let disk = IncludedDisk(volumeUUID: name, name: name, path: "/Volumes/" + name, isMounted: !away, exception: exception)
        return DiskReading(name: name, path: "/Volumes/" + name, volumeUUID: name, history: VolumeHistoryModel(diagnostics: diagnostics),
                           included: included ? disk : nil, model: nil)
    }

    private func curve(_ used: [[(ago: TimeInterval, used: Int64)]]) -> DiskCurve {
        let segments = used.map { $0.map { VolumeChartPoint(date: now - $0.ago, occupiedBytes: $0.used) } }
        return DiskCurve(id: "a", name: "A", colorIndex: 0, trend: .init(range: now - 3600...now, segments: segments, complete: false),
                         capacity: 1000 * gigabyte)
    }

    func testEachDiskHasItsOwnScaleAroundTheStart() throws {
        let quiet = curve([[(300, 50 * gigabyte), (200, 50 * gigabyte + 10_000_000), (100, 50 * gigabyte - 10_000_000)]])
        XCTAssertEqual(quiet.trend.segments[0].map { quiet.height(of: $0) }, [0, 0.01, -0.01])
        XCTAssertEqual(quiet.change, -10_000_000)

        let busy = curve([[(300, 50 * gigabyte), (200, 90 * gigabyte)], [(100, 30 * gigabyte)]])
        XCTAssertEqual(busy.trend.segments.joined().map { busy.height(of: $0) }, [0, 1, -0.5])
        XCTAssertEqual(busy.change, -20 * gigabyte)
        XCTAssertEqual(busy.available(at: try XCTUnwrap(busy.end)), 970 * gigabyte)

        let single = curve([[(100, 5 * gigabyte)]])
        XCTAssertNil(single.change)
        XCTAssertNil(curve([]).change)
        XCTAssertEqual(curve([]).range, DiskCurve.smallestRange)
    }

    func testLegendUsesTheVisibleSamplesEvenWhileLoading() throws {
        let recorded = try record([(105, 10), (95, 20), (85, 30), (35, 19)], in: "live")
        let report = try XCTUnwrap(recorded.reports(at: try XCTUnwrap(recorded.newestSample))[.minute])
        XCTAssertEqual(report.segments.first?.first?.date, now - 95)
        XCTAssertEqual(report.occupiedChange, -1)
        XCTAssertEqual(report.availableChange, 1)
        XCTAssertEqual(report.usedChanges["/Volumes/live"], -1)
        let domain = report.from...report.latest.date
        for state in [DiskCurve.State.ready, .loading, .failed] {
            let curve = DiskCurve.showing(reading("live"), index: 0, report: report, domain: domain, historical: nil, state: state)
            XCTAssertEqual(curve.change, -1)
            XCTAssertEqual(curve.state, state)
            XCTAssertEqual(curve.trend.segments, report.segments)
            XCTAssertLessThan(curve.height(of: try XCTUnwrap(curve.end)), 0)
        }
        let past = recorded.trend(in: now - 105...now - 85)
        let browsing = DiskCurve.showing(reading("live"), index: 0, report: report, domain: past.range, historical: past, state: .ready)
        XCTAssertEqual(browsing.change, 20)
        let away = DiskCurve.showing(reading("live", away: true), index: 1, report: report, domain: now - 85...now,
                                     historical: nil, state: .ready)
        XCTAssertEqual(away.change, -11)
        XCTAssertEqual(away.end?.date, now - 35)
    }

    func testBothPanelsAndTimelineReadEachDiskAtTheSelectedTime() async throws {
        let own = reading("own", included: false), away = reading("away", away: true)
        let ownHistory = try record([(60, 100), (30, 80), (0, 50)], in: "own")
        try record([(60, 300), (30, 320)], in: "away")
        await away.history.loadStored()
        let (queries, _) = try DirectoryQueryFixture.make(start: now - 60, end: now)
        let query = TimelineQuery(queries: queries, readVolume: { ownHistory.historicalReport(from: $0, through: $1) },
                                  disks: [own, away], diskOnly: true, interval: 60, liveDirectory: "/r", now: now,
                                  filters: nil, previous: nil)
        func load(_ selection: TimelineSelection) async -> TimelinePresentation {
            await query.load(.init(selection: selection, directory: "/r", identity: [], source: .disk))
        }
        let point = await load(.point(now - 60))
        XCTAssertEqual(point.diskReports[own.id]?.latestOccupiedBytes, 100)
        XCTAssertEqual(point.diskReports[away.id]?.latestOccupiedBytes, 300)
        let range = await load(.range(now - 60...now - 30))
        let groups = DiskGroup.groups([own, away], report: { range.diskReports[$0.id] }, isSelection: true)
        XCTAssertEqual(groups.map(\.id), [own.id, away.id])
        XCTAssertEqual(groups.map(\.used), [80, 320])
        XCTAssertEqual(groups.map(\.change), [-20, 20])
        XCTAssertEqual(groups.map { $0.distribution.map(\.bytes) }, [[80, 1000 * gigabyte - 80], [320, 1000 * gigabyte - 320]])
        let capacity = reading("capacity", exception: .off)
        let live = DiskGroup.groups([own, away, capacity], report: { $0.id == away.id ? away.history.reports[.hour] : range.diskReport },
                                    isSelection: false)
        XCTAssertEqual(live.map(\.change), [-20, nil, -20])
        XCTAssertEqual(live.map(\.used), [80, 320, 80])
        let missing = await load(.point(now - 300))
        XCTAssertTrue(missing.diskReports.isEmpty)
    }

    func testOnlyVolumesOfOneContainerShareFreeSpace() throws {
        let cases: [[String: Int64]] = [[:], ["/Media": 600], ["/Media": 400, "/Work": 200]]
        for used in cases {
            let latest = VolumeCapacitySample(date: now, available: 400, used: used, capacity: 1000)
            let report = VolumeCapacityReport(from: now - 60, latest: latest, latestOccupiedBytes: 600,
                                              occupiedChange: 10, availableChange: -10, usedChanges: [:], segments: [], complete: true)
            let rows = VolumeDisplayRow.rows(for: report, includesAvailable: true)
            XCTAssertEqual(rows.map(\.bytes).reduce(0, +), 1000)
            let free = try XCTUnwrap(rows.last)
            XCTAssertEqual(free.bytes, 400)
            XCTAssertEqual(InterfaceLanguage.simplifiedChinese.text(free.name), used.count > 1 ? "共享可用空间" : "磁盘可用空间")
            XCTAssertEqual(InterfaceLanguage.english.text(free.name), used.count > 1 ? "Shared free space" : "Disk free space")
        }
    }

    func testShortDisconnectSplitsOneMinuteEvenAfterReload() throws {
        let id = UUID(), log = DiskConnectionLog(base: folder)
        let mount = MountedDisk(path: "/Volumes/A", name: "A", volumeUUID: UUID().uuidString)
        log.update([id: mount], at: now - 61)
        log.update([:], at: now - 40)
        log.update([id: mount], at: now - 25)
        let name = "DiskHistory/" + id.uuidString
        try record([(55, 100), (50, 80), (20, 150), (10, 120)], in: name)
        let history = VolumeHistory(reading: self.history(name), now: now)
        let report = try XCTUnwrap(history.reports(at: try XCTUnwrap(history.newestSample))[.minute])
        XCTAssertEqual(report.segments.map { $0.map(\.occupiedBytes) }, [[100, 80], [150, 120]])
        XCTAssertFalse(report.complete)
        XCTAssertNil(history.historicalReport(from: now - 30, through: nil))
        XCTAssertNil(history.historicalReport(from: now - 24, through: nil))
        XCTAssertEqual(history.historicalReport(from: now - 20, through: nil)?.latestOccupiedBytes, 150)
    }

    func testChoiceFollowsTheListedDisks() {
        let own = reading("own", included: false), other = reading("other")
        XCTAssertEqual(DiskCurveChoice.disk(other.id).available(in: [own, other]), .disk(other.id))
        XCTAssertEqual(DiskCurveChoice.disk(other.id).available(in: [own]), .own)
        XCTAssertEqual(DiskCurveChoice.all.available(in: [own, other]), .all)
        XCTAssertEqual(DiskCurveChoice.all.available(in: [own]), .own)
        XCTAssertEqual(DiskCurveMenu(disks: [own, other], choice: .constant(.disk(other.id))).selectedDisk?.id, other.id)
        XCTAssertEqual(DiskCurveMenu(disks: [own], choice: .constant(.disk(other.id))).selectedDisk?.id, own.id)
        XCTAssertNil(DiskCurveMenu(disks: [own, other], choice: .constant(.all)).selectedDisk)
    }

    func testCurveHasTheRecordedPointsAndNoLineWhileAway() throws {
        // Connected for 5 minutes, away for 20, connected again.
        let first = (0..<30).map { (ago: 3000 - 10 * Double($0), used: Int64($0) * gigabyte) }
        let second = (0..<60).map { (ago: 600 - 10 * Double($0), used: Int64(100 - $0) * gigabyte) }
        let recorded = try record(first + second, in: "disk")
        let report = try XCTUnwrap(recorded.reports(at: try XCTUnwrap(recorded.newestSample))[.hour])
        XCTAssertEqual(report.segments.map(\.count), [30, 60])
        XCTAssertEqual(report.segments.joined().map(\.occupiedBytes), (first + second).map(\.used))
        XCTAssertEqual(report.segments.joined().map(\.date), (first + second).map { now - $0.ago })
        XCTAssertEqual(report.occupiedChange, 41 * gigabyte)

        let window = try XCTUnwrap(DiskCurve.window([report]))
        XCTAssertEqual(window.upperBound, now - 10)
        let curve = DiskCurve(id: "disk", name: "disk", colorIndex: 0,
                              trend: VolumeCapacityTrend(range: window, segments: report.segments, complete: report.complete).showing(window),
                              capacity: report.latest.capacity)
        XCTAssertEqual(curve.trend.segments.count, 2)
        XCTAssertNil(curve.trend.observation(at: now - 1500, tolerance: 60), "A value was shown while the disk was away")
        XCTAssertEqual(curve.change, 41 * gigabyte)
    }

    func testDiskThatIsAwayShowsItsStoredHistory() async throws {
        try record([(7200, 10 * gigabyte), (7100, 12 * gigabyte), (900, 20 * gigabyte), (840, 23 * gigabyte)], in: "away")
        let files = try FileManager.default.contentsOfDirectory(atPath: history("away").path)
        let before = try files.map { try Data(contentsOf: history("away").appendingPathComponent($0)) }
        let disk = reading("away", away: true)
        await disk.history.loadStored()
        let report = try XCTUnwrap(disk.history.reports[.hour])
        XCTAssertEqual(report.latestOccupiedBytes, 23 * gigabyte)
        XCTAssertEqual(report.latest.date, now - 840)

        // On the time axis of the connected disk, the line ends where the disk went away.
        let live = now - 3600...now
        let shown = VolumeCapacityTrend(range: live, segments: report.segments, complete: report.complete).showing(live)
        XCTAssertEqual(shown.segments.last?.last?.date, now - 840)
        XCTAssertFalse(shown.complete)
        let trend = await disk.history.trend(in: now - 8000...now, stored: true)
        XCTAssertEqual(trend?.segments.map { $0.map(\.occupiedBytes) }, [[10 * gigabyte], [12 * gigabyte], [20 * gigabyte, 23 * gigabyte]])
        let selected = await disk.history.historicalReport(from: now - 900, through: now - 840, stored: true)
        XCTAssertEqual(selected?.occupiedChange, 3 * gigabyte)

        // Reading never changes what another process records.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: history("away").path), files)
        XCTAssertEqual(try files.map { try Data(contentsOf: history("away").appendingPathComponent($0)) }, before)
        try record([(60, 30 * gigabyte)], in: "away")
        let newer = await disk.history.trend(in: now - 8000...now, stored: true)
        XCTAssertEqual(newer?.segments.last?.last?.occupiedBytes, 30 * gigabyte)
    }
}

extension DiskCurveTests {
    func testMergedQualityFollowsTheContributingDisksAndHolder() async throws {
        func source(_ path: String, _ key: String) -> IndexViewModel {
            let model = IndexViewModel(snapshotURL: folder.appendingPathComponent(key + ".shidx"))
            model.rootPath = path
            let store = IndexStore(rootPath: path, records: [DirectoryQueryFixture.item(path, 1)])
            model.controller = IndexController(rootPath: path, store: store)
            model.refresh()
            return model
        }
        let primary = source("/r", "primary")
        let external = source("/r/d", "external")
        let published = await eventually { primary.recordsCount > 0 && external.recordsCount > 0 }
        XCTAssertTrue(published)
        var lost = MonitoringStatus()
        lost.pendingVerificationSince = now
        external.publishCoverageStatus(lost)
        let disk = DiskReading(name: "Backup", path: external.rootPath, volumeUUID: "backup",
            history: reading("Backup").history, included: .init(volumeUUID: "backup", name: "Backup",
            path: external.rootPath, isMounted: true, exception: nil), model: external)
        let offline = reading("Offline", away: true)
        let excluded = reading("Excluded", exception: .excluded)
        let scope = DiskScope(model: primary, others: [disk, offline, excluded])
        primary.includesOtherDisks = true
        XCTAssertEqual(scope.readingQuality.notices.filter { $0.issue == .pending }.map(\.source), ["Backup"])
        XCTAssertEqual(scope.readingQuality.notices.filter { $0.issue == .omitted }.map(\.source), ["Offline"])
        primary.includesOtherDisks = false
        XCTAssertFalse(scope.readingQuality.hasWarning)
        var nested = DiskScope(model: primary, others: [])
        nested.holder = external
        XCTAssertEqual(nested.readingQuality.primary(), .pending)
        external.publishCoverageStatus(MonitoringStatus())
        XCTAssertFalse(nested.readingQuality.hasWarning)
        XCTAssertEqual(nested.readingQuality.primary(), .saved)
    }
}
