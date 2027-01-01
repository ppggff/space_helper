import XCTest
@testable import SpaceHelperApp
@testable import SpaceHelperCore
@testable import SpaceHelperEngine

@MainActor
final class CapacityHistoryTests: XCTestCase {
    func testQuietCapacityCadenceResumesOnChange() {
        var cadence = CapacityCadence()
        for _ in 0..<5 { XCTAssertNil(cadence.changedInterval(unchanged: true)) }
        XCTAssertEqual(cadence.changedInterval(unchanged: true), 30)
        XCTAssertNil(cadence.changedInterval(unchanged: true))
        XCTAssertEqual(cadence.changedInterval(unchanged: false), 10)
        XCTAssertNil(cadence.changedInterval(unchanged: false))
        var status = MonitoringStatus()
        status.pendingVerificationSince = Date()
        XCTAssertEqual(String(localized: IndexViewModel.monitoringStatusMessage(for: status)), "监控中 · 部分数据待核对")
    }

    func testVolumeHistory() throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("space-helper-volume-history-\(UUID())")
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let directory = fixture.appendingPathComponent("history")
        let diagnostic = fixture.appendingPathComponent("diagnostic.jsonl")
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let importDate = ISO8601DateFormatter().string(from: start.addingTimeInterval(-120))
        let legacy = """
        {"category":"volume_capacity","date":"\(importDate)","details":{"availableBytes":"1400","usedBytes /System/Volumes/Data":"500"}}
        """
        try Data(legacy.utf8).write(to: diagnostic)

        func sample(_ seconds: TimeInterval, available: Int64, used: Int64, capacity: Int64 = 2_500) -> VolumeCapacitySample {
            VolumeCapacitySample(date: start.addingTimeInterval(seconds), available: available,
                                 used: [VolumeCapacitySample.dataMount: used], capacity: capacity)
        }

        let history = VolumeHistory(directory: directory, retentionDays: 7, now: start)
        history.restore(diagnostics: [diagnostic])
        history.record(sample(0, available: 1_000, used: 900))
        history.record(sample(8, available: 200, used: 1_700))
        let latest = sample(52, available: 900, used: 1_000)
        history.record(latest)
        history.flush()

        let restored = VolumeHistory(directory: directory, retentionDays: 7, now: start + 58)
        restored.restore(diagnostics: [])
        let current = sample(60, available: 850, used: 1_050)
        restored.record(current)
        let reports = restored.reports(at: current)
        let point = restored.historicalReport(from: start + 59, through: nil)
        let selection = restored.historicalReport(from: start, through: start + 59)
        guard point?.latest.date == latest.date, point?.availableChange == nil,
              selection?.latest.date == latest.date, selection?.availableChange == -100,
              selection?.usedChanges[VolumeCapacitySample.dataMount] == 100,
              restored.historicalReport(from: start + 151, through: nil) == nil else {
            throw Failure("Historical disk reports used a future sample or a missing endpoint")
        }
        let boundaryHistory = VolumeHistory(directory: directory, retentionDays: 7, now: start)
        boundaryHistory.record(sample(-1, available: 1_400, used: 500))
        boundaryHistory.record(sample(0, available: 1_000, used: 900))
        boundaryHistory.record(sample(30, available: 950, used: 950))
        let inside = boundaryHistory.historicalReport(from: start, through: start + 30)
        guard inside?.availableChange == -50, inside?.occupiedChange == 50, inside?.complete == true,
              boundaryHistory.historicalReport(from: start + 4, through: start + 30)?.availableChange == nil,
              boundaryHistory.historicalReport(from: start + 4, through: start + 20) == nil else {
            throw Failure("Historical disk report counted a sample outside the selected range")
        }
        let addedRanges: [(ChangeInterval, TimeInterval)] = [(.threeHours, 10_800), (.sixHours, 21_600),
                                                            (.twelveHours, 43_200), (.threeDays, 259_200)]
        for (interval, seconds) in addedRanges {
            guard let report = reports[interval], report.from == current.date - seconds,
                  report.segments.last?.last?.date == current.date else {
                throw Failure("Disk history did not cover the new time range \(interval.rawValue)")
            }
        }
        guard let hour = reports[.hour], hour.availableChange == -550, hour.occupiedChange == 550,
              hour.latestOccupiedBytes == 1_650,
              hour.usedChanges[VolumeCapacitySample.dataMount] == 550,
              !hour.complete,
              hour.segments.count == 2,
              hour.segments.flatMap({ $0 }).contains(where: { $0.occupiedBytes == 2_300 }) else {
            throw Failure("Volume capacity history lost its migration, outage or peak usage")
        }
        let retainedPeak = restored.historicalReport(from: start + 8, through: nil)
        let peakOnly = restored.historicalReport(from: start + 4, through: start + 15)
        guard retainedPeak?.latest.date == start + 8, retainedPeak?.latestOccupiedBytes == 2_300,
              retainedPeak?.latest.used.isEmpty == true, peakOnly?.latestOccupiedBytes == 2_300,
              peakOnly?.occupiedChange == nil, peakOnly?.usedChanges.isEmpty == true else {
            throw Failure("A retained extremum borrowed the wrong total or volume breakdown")
        }
        let older = restored.trend(in: (start - 120)...(start + 10))
        let narrow = restored.trend(in: (start + 5)...(start + 15))
        let empty = restored.trend(in: (start - 90)...(start - 60))
        guard restored.oldestSample == start - 120, !older.complete, older.segments.count == 2,
              older.segments.joined().filter({ !$0.isInterpolated }).map(\.occupiedBytes) == [1_100, 1_500, 2_300],
              narrow.complete, narrow.segments.first?.map(\.occupiedBytes) == [2_000, 2_300, 2_189],
              narrow.segments.first?.map(\.isInterpolated) == [true, false, true],
              !empty.complete, empty.segments.isEmpty else {
            throw Failure("A historical disk window lost an extremum or drew through an outage")
        }
        let limits = (start - 120)...(start + 60)
        let firstWindow = (start - 1)...(start + 15)
        let nextWindow = start...(start + 16)
        let buffered = VolumeCapacityTrend.bufferedRange(around: firstWindow, within: limits)
        let cached = restored.trend(in: buffered)
        let betweenSamples = cached.showing((start + 12)...(start + 22))
        guard betweenSamples.segments.count == 1,
              betweenSamples.segments.first?.map(\.date) == [start + 12, start + 22],
              betweenSamples.segments.first?.allSatisfy(\.isInterpolated) == true,
              older.showing((start - 90)...(start - 60)).segments.isEmpty else {
            throw Failure("Disk chart clipping dropped a crossing line or joined separate sessions")
        }
        guard buffered == VolumeCapacityTrend.bufferedRange(around: nextWindow, within: limits),
              cached.covers(firstWindow), cached.covers(nextWindow),
              !cached.covers((start + 7)...(start + 9)),
              cached.showing((start + 5)...(start + 15)) == narrow else {
            throw Failure("Panning the disk trend did not reuse nearby samples or recover the visible window")
        }
        let quiet = VolumeUsageScale(minimum: 3_370_000_000, maximum: 3_371_000_000)
        let shifted = VolumeUsageScale(minimum: 3_369_000_000, maximum: 3_372_000_000)
        let overnight = VolumeUsageScale(minimum: 3_020_000_000, maximum: 22_270_000_000)
        guard quiet.lower == shifted.lower, quiet.upper == shifted.upper,
              overnight.position(of: 3_020_000_000) <= 1,
              overnight.position(of: 22_270_000_000) >= 0,
              overnight.position(of: 3_020_000_000) > overnight.position(of: 22_270_000_000) else {
            throw Failure("The disk plot amplified tiny writes or clipped overnight used-space changes")
        }
        let second = sample(74, available: 800, used: 1_100)
        restored.record(second)
        let reclaimed = sample(80, available: 950, used: 950)
        restored.record(reclaimed)
        guard restored.reports(at: reclaimed)[.minute]?.occupiedChange == -50 else {
            throw Failure("Released space was not reported as a decrease in disk usage")
        }
        let resized = VolumeHistory(directory: fixture.appendingPathComponent("resized"), retentionDays: 7, now: start)
        let beforeResize = sample(0, available: 1_000, used: 900)
        let peak = sample(8, available: 1_050, used: 900, capacity: 3_500)
        let afterResize = sample(16, available: 1_100, used: 900, capacity: 3_000)
        for sample in [beforeResize, peak, afterResize] { resized.record(sample) }
        let resizeReport = resized.reports(at: afterResize)[.hour]
        guard resizeReport?.availableChange == 100, resizeReport?.occupiedChange == 400,
              resizeReport?.segments.flatMap({ $0 }).map(\.occupiedBytes) == [1_500, 2_450, 1_900] else {
            throw Failure("Disk usage history lost an extremum or used the wrong capacity after a resize")
        }
        // Warm the minute order, then update a minute and append its successor.
        let boundary = sample(110, available: 800, used: 1_100)
        let newest = sample(170, available: 700, used: 1_200)
        restored.record(boundary)
        let merged = restored.reports(at: boundary)[.minute]
        restored.record(newest)
        let advanced = restored.reports(at: newest)[.minute]
        guard merged?.segments.last?.last?.date == boundary.date,
              advanced?.segments.first?.first?.date == boundary.date,
              advanced?.segments.last?.last?.date == newest.date,
              advanced?.occupiedChange == 100, advanced?.availableChange == -100 else {
            throw Failure("Disk report missed a new minute or its exact baseline")
        }
        let dense = VolumeHistory(directory: fixture.appendingPathComponent("dense"), retentionDays: 7, now: start)
        for offset in stride(from: 0, through: 60, by: 10) {
            dense.record(sample(Double(offset), available: Int64(900 + offset), used: 1000))
        }
        let middle = dense.historicalReport(from: start + 20, through: nil)
        let partial = dense.historicalReport(from: start + 9, through: start + 31)
        guard middle?.latest.date == start + 20, middle?.latestOccupiedBytes == 1_580,
              middle?.latest.used[VolumeCapacitySample.dataMount] == 1000,
              partial?.latest.date == start + 30, partial?.occupiedChange == -20,
              partial?.segments.first?.map(\.date) == [start + 10, start + 20, start + 30] else {
            throw Failure("A selected disk point or sub-minute range dropped recent observations")
        }
        let raw = dense.trend(in: start...(start + 60))
        guard raw.segments.first?.count == 7, raw == dense.reports(at: sample(60, available: 960, used: 1000))[.minute].map({
            VolumeCapacityTrend(range: start...(start + 60), segments: $0.segments, complete: $0.complete)
        }) else { throw Failure("Recent disk observations were lost before drawing") }
        let offset = sample(86_437, available: 800, used: 1_100)
        let aligned = dense.reports(at: offset)
        for interval in ChangeInterval.allCases where interval.seconds > 60 && interval.seconds <= 86_400 {
            guard aligned[interval]?.from == start + (86_400 - interval.seconds) else {
                throw Failure("Disk and directory baselines use different minutes")
            }
        }
    }

    func testReconciliation() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let activity = SpaceActivity(root: "/", now: start - 30)
        let path = "/restricted"
        activity.observeRestricted(path: path, measured: 10, indexed: 0, now: start + 2)
        activity.observeRestricted(path: path, measured: 110, indexed: 0, now: start + 4)
        var ledger = CapacityReconciliation()
        var closed: CapacityMinute?
        func sample(_ time: Int) -> VolumeCapacitySample {
            let step: Int64 = time < 0 ? 0 : 1
            return VolumeCapacitySample(date: start + Double(time),
                                        available: 3_000_000_000 - step * 400_000_100,
                                        used: [VolumeCapacitySample.dataMount: 1_000_000_000 + step * 500_000_100,
                                               "/System/Volumes/VM": 200_000_000 - step * 100_000_000],
                                        capacity: 5_000_000_000)
        }
        for time in stride(from: -2, through: 60, by: 2) {
            if let minute = ledger.observe(sample(time)) { closed = minute }
        }
        guard let closed else { throw Failure("Missing capacity reconciliation") }
        let details = closed.event(activity: activity, caughtUp: true).details
        guard details["status"] == "sampled", details["unexplainedBytes"] == "500000000",
              details["largeResidual"] == "true", details["source.restricted"] == "100",
              details["vmDeltaBytes"] == "-100000000", details["outsideDataBytes"] == "-100000000",
              details["largestStepBytes"] == "400000100",
              closed.event(activity: activity, caughtUp: false).details["status"] == "unverified",
              ledger.observe(sample(180))?.event(activity: activity, caughtUp: true).details["status"] == "missingCapacity"
        else { throw Failure("Capacity sample gap, volume split or threshold mismatch") }
    }

    func testAllocationProbeBudget() throws {
        let scheduler = AllocationProbes()
        let controller = IndexController(rootPath: "/fixture")
        let firstLocation = UUID()
        let secondLocation = UUID()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let entries = (0..<320).flatMap { number in
            let metadata = FileMetadata(path: "/fixture/disk-\(number)",
                identity: FileIdentity(deviceID: 1, fileID: UInt64(number + 1)),
                physicalDeviceID: 1, kind: .file, logicalSize: 2_000_000_000,
                allocatedSize: 4096, dataAllocatedSize: 4096, linkCount: 1, cloneID: nil,
                cloneReferenceCount: 1, flags: 0, extendedFlags: 0,
                modificationSeconds: 0, modificationNanoseconds: 0)
            return [firstLocation, secondLocation].map {
                AllocationProbes.Candidate(location: $0, controller: controller, metadata: metadata)
            }
        }
        let candidates = Dictionary(grouping: entries, by: \.key)
        for key in candidates.keys { scheduler.states[key] = AllocationProbes.ProbeState(discovered: start) }
        let settings = AllocationProbeSettings()
        controller.requiredVolume = UUID()
        XCTAssertTrue(scheduler.plan(candidates, settings: settings, now: start, urgent: true).isEmpty)
        controller.requiredVolume = nil
        var tested = Set<AllocationProbes.Key>()
        for round in 0..<10 {
            let now = start + Double(round * 60)
            let batch = scheduler.plan(candidates, settings: settings, now: now, urgent: false)
            guard batch.count == 32, tested.isDisjoint(with: batch),
                  scheduler.plan(candidates, settings: settings, now: now + 15, urgent: true).isEmpty else {
                throw Failure("Sparse file rechecks exceeded the shared volume budget or repeated a round early")
            }
            tested.formUnion(batch)
            for key in batch { scheduler.states[key]?.lastAttempt = now }
        }
        guard tested.count == 320 else { throw Failure("Sparse file rechecks starved queued files") }
    }

    func testCalibrationSchedule() throws {
        let start = Date()
        var partial = CalibrationJournal()
        for day in [0, 3, 6] {
            let date = start.addingTimeInterval(Double(day * 86_400))
            guard partial.fullDue(at: date, interval: 259200) else { throw Failure("Partial calibration never retries") }
            partial.recordPartial(date: date, baseDays: 3)
            guard partial.lastFullCalibrationDate == nil, !partial.fullDue(at: date + 300, interval: 259200) else {
                throw Failure("Partial calibration advanced the full watermark or retried too soon")
            }
        }
        var journal = CalibrationJournal()
        journal.recordFull(allocated: 100, deviation: 0, baseDays: 3, date: start)
        guard journal.nextFullCalibrationDate == start.addingTimeInterval(3 * 86_400) else {
            throw Failure("SpaceHelperApp initial calibration schedule self-test failed")
        }
        journal.recordFull(allocated: 100, deviation: 0, baseDays: 3, date: start)
        guard journal.nextFullCalibrationDate == start.addingTimeInterval(6 * 86_400) else {
            throw Failure("SpaceHelperApp calibration extension self-test failed")
        }
        journal.recordFull(allocated: 200_000_000, deviation: 199_999_900, baseDays: 6, date: start)
        guard journal.nextFullCalibrationDate == start.addingTimeInterval(3 * 86_400) else {
            throw Failure("SpaceHelperApp calibration shortening self-test failed")
        }
    }
}

@MainActor
final class VolumeLifecycleTests: XCTestCase {
    private let id = UUID().uuidString
    private let mount = "/Volumes/Invented"
    private func disk(_ path: String, _ media: UInt64, volume: String? = nil) -> MountedDisk {
        let key = PassiveMounts.Key(path: path, source: "/dev/test", fsid: 10, media: media)
        return MountedDisk(path: path, name: "Fixture", volumeUUID: volume ?? id, attachment: key)
    }

    func testPassiveLegacyVolumeStartsWithCapacityOnly() {
        func kind(_ system: String, _ roles: [String] = []) -> DiskKind {
            DiskKind.classify(transport: "USB", model: nil, fileSystem: system, roles: roles, hasBackupFolder: nil)
        }
        XCTAssertEqual(kind("hfs"), .unknown)
        XCTAssertEqual(kind("apfs", ["Backup"]), .timeMachine)
        XCTAssertEqual(kind("apfs"), .regular)
        XCTAssertEqual(kind("exfat"), .regular)
    }

    func testWholeDiskUsesOnlyMountIdentityAndRejectsAmbiguousReplacement() {
        let presence = FolderPresence()
        let location = MonitorLocation(id: UUID(), path: mount, kind: .customDirectory, isEnabled: true,
                                       excludedPaths: [], volumeUUID: id, volumeRoot: "/")
        func state(_ disks: [MountedDisk]) -> LocationState {
            presence.state(location, mounted: disks, allowsDiskImages: false)
        }
        let original = disk(mount, 1)
        XCTAssertEqual(state([original]).availability, .connected)
        XCTAssertEqual(state([]).availability, .disconnected)
        XCTAssertEqual(state([disk(mount, 2, volume: UUID().uuidString)]).availability, .disconnected)
        let moved = disk(mount + " A", 2)
        XCTAssertEqual(state([moved]).mountPath, moved.path)
        XCTAssertEqual(state([moved, disk(mount + " B", 3)]).availability, .disconnected)
        XCTAssertNil(state([original, moved]).mountPath)
        var image = original
        image.kind = .image
        XCTAssertEqual(state([image]).availability, .disconnected)
        XCTAssertFalse(original.sameMount(as: disk(mount, 55)))
    }

    func testQuickReconnectMarksOnlyUnobservedIntervalUnknown() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let log = DiskConnectionLog(base: base)
        let a = disk(mount, 1), b = disk(mount, 2)
        let key = a.location.id
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        log.update([key: a], at: start)
        log.update([key: a], at: start + 20)
        log.update([key: b], at: start + 30)
        log.update([key: b], at: start + 40)
        let history = DiskConnectionLog(base: base).entries(for: key)
        XCTAssertEqual(history.count, 2)
        XCTAssertEqual(DiskConnection.wasConnected(in: history, at: start + 10), true)
        XCTAssertNil(DiskConnection.wasConnected(in: history, at: start + 24))
        XCTAssertEqual(DiskConnection.wasConnected(in: history, at: start + 32), true)
    }

    func testExternalCapacityConsumesEachChangeOnceAndIgnoresItsOwnEcho() {
        var source = disk(mount, 1)
        source.space = .init(blocks: 1000, free: 500, blockSize: 4096)
        var sampler = ExternalCapacitySampling()
        var calls = 0
        func read(_ t: Double, _ stamp: Double?, _ free: Int64 = 400) -> Int64? {
            sampler.sample(source, change: stamp, uptime: t) {
                calls += 1
                return (VolumeCapacitySample(date: Date(), available: free * 4096, used: [:], capacity: 1000 * 4096), "")
            }?.sample.available
        }
        XCTAssertEqual(read(0, nil), 500 * 4096)
        XCTAssertEqual(read(10, 5), 400 * 4096)
        XCTAssertNil(read(20, 5))
        source.space = .init(blocks: 1000, free: 400, blockSize: 4096)
        XCTAssertNil(read(30, 5))
        XCTAssertNil(read(40, 5))
        XCTAssertNil(read(50, nil))
        XCTAssertEqual(calls, 1)
        source.space = .init(blocks: 1000, free: 800, blockSize: 4096)
        XCTAssertEqual(read(60, 58), 800 * 4096)
        XCTAssertNil(read(70, 58))
        XCTAssertNil(read(80, 57))
        XCTAssertEqual(calls, 1)
    }

    func testExternalCapacityCoalescesWritesAndNeverRetriesOnIdleTicks() {
        var sampler = ExternalCapacitySampling()
        let source = disk(mount, 1)
        var calls = 0
        func read(_ t: Double, _ stamp: Double?) {
            XCTAssertNil(sampler.sample(source, change: stamp, uptime: t) {
                calls += 1
                return nil
            })
        }
        read(0, nil)
        read(10, 8)
        read(20, 18)
        read(30, 29)
        XCTAssertEqual(calls, 1)
        read(40, 29)
        XCTAssertEqual(calls, 2)
        read(50, 48)
        read(60, nil)
        read(90, nil)
        read(120, nil)
        XCTAssertEqual(calls, 2)
    }

    func testPassiveCapacityDoesNotFillSleepWithRepeatedSamples() throws {
        var value = disk(mount, 1)
        XCTAssertNil(VolumeDiagnostics.passiveSample(value, previous: nil))
        value.space = .init(blocks: 1200, free: 499, blockSize: 4096)
        let sample = try XCTUnwrap(VolumeDiagnostics.passiveSample(value, previous: nil)?.sample)
        XCTAssertEqual(sample.capacity, 1200 * 4096)
        XCTAssertEqual(sample.available, 499 * 4096)
        let before = value.space
        XCTAssertNil(VolumeDiagnostics.passiveSample(value, previous: before))
        value.space = .init(blocks: 1200, free: 400, blockSize: 4096)
        XCTAssertEqual(VolumeDiagnostics.passiveSample(value, previous: before)?.sample.available, 400 * 4096)
        XCTAssertNil(PassiveMounts.Space(blocks: .max, free: 1, blockSize: 4096))
        XCTAssertNil(PassiveMounts.Space(blocks: 1, free: 2, blockSize: 4096))
    }

    func testFolderRemovalAndRecreationInvalidatePresenceWithoutPollingItsPath() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let child = base.appendingPathComponent("child")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let uuid = try XCTUnwrap(RootIdentity.read(base.path)?.volumeUUID?.uuidString)
        let source = disk(base.path, 7, volume: uuid)
        let location = MonitorLocation(id: UUID(), path: child.path, kind: .customDirectory,
                                       isEnabled: true, excludedPaths: [], volumeUUID: uuid, volumeRoot: "/child")
        let presence = FolderPresence()
        func state() -> LocationAvailability {
            presence.state(location, mounted: [source], allowsDiskImages: true).availability
        }
        XCTAssertEqual(state(), .connected)
        try FileManager.default.removeItem(at: child)
        let gone = await eventually { state() == .missing }
        XCTAssertTrue(gone)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        let back = await eventually { state() == .connected }
        XCTAssertTrue(back)
        presence.retain([])
    }
}

extension VolumeLifecycleTests {
    func testPassiveCapacityRetriesLocalCommitWithoutSamplingTheDrive() throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: parent) }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let history = VolumeHistory(directory: parent, retentionDays: 7, now: start)
        let first = VolumeCapacitySample(date: start, available: 500, used: [:], capacity: 1024)
        let last = VolumeCapacitySample(date: start + 120, available: 300, used: [:], capacity: 1024)
        history.record(first)
        try history.commit()
        history.space = .init { _ in 0 }
        history.record(last)
        XCTAssertThrowsError(try history.commit()) { XCTAssertEqual(CheckpointIssue($0), .lowSpace) }
        XCTAssertEqual(VolumeHistory(reading: parent, now: start + 120).newestSample, first)
        history.space = .system
        try history.commit()
        XCTAssertEqual(VolumeHistory(reading: parent, now: start + 120).newestSample, last)
    }

    func testUnsavedIsDifferentFromLiveCoverageAndHistoricalGaps() throws {
        var status = MonitoringStatus()
        status.isWatching = true
        status.eventQueueCaughtUp = true
        status.indexWriteIssue = .lowSpace
        status.historyWriteIssue = .writeFailed
        status.issueCounts = [EPERM: 2]
        let restored = try JSONDecoder().decode(MonitoringStatus.self, from: JSONEncoder().encode(status))
        var quality = ReadingQuality(basis: .estimated)
        quality.include(IndexHealth(restored), name: "Test")
        XCTAssertEqual(quality.primary(), .lowSpace)
        XCTAssertTrue(quality.notices.contains { $0.issue == .unsavedHistory })
        XCTAssertTrue(quality.notices.contains { $0.issue == .unsavedIndex })
        XCTAssertTrue(quality.notices.contains { $0.issue == .permission })
        XCTAssertFalse(quality.rateUnavailable)
        var past = ReadingQuality(basis: .history)
        past.include(IndexHealth(restored), name: "Test")
        XCTAssertTrue(past.notices.isEmpty)
        let old = try JSONEncoder().encode(MonitoringStatus())
        let decoded = try JSONDecoder().decode(MonitoringStatus.self, from: old)
        XCTAssertNil(decoded.indexWriteIssue)
        XCTAssertNil(decoded.historyWriteIssue)
    }
}
