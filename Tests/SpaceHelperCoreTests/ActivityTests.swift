import Darwin
import Foundation
import XCTest
@testable import SpaceHelperCore

final class ActivityTests: XCTestCase {
    func testVerifiedScopeTransitionKeepsBucketsWithoutADeletion() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let original = SpaceActivity(root: "/r", now: start)
        original.record(["/r/keep/a": 3000, "/r/skip/b": 1000], source: .live, now: start + 10)
        let archive = original.archive(scope: ["journal"], fileSystemVolumeUUID: "volume",
                                       eventID: 5, records: 4, allocated: 4000, now: start + 90)
        let next = SpaceActivity(root: "/r", now: start + 150)
        let mode = next.restore(archive, scope: ["journal", "/r/skip"], fileSystemVolumeUUID: "volume",
                                eventID: 5, records: 4, allocated: 4000, preserveScopeHistory: true)
        XCTAssertEqual(mode, .unverified)
        next.record(["/r/skip/b": -1000], source: .replay, now: start + 151)
        next.caughtUp(now: start + 152)
        next.record(["/r/keep/b": 20], source: .live, now: start + 154)
        let report = next.report(directory: "/r", interval: 3600, now: start + 180)
        XCTAssertEqual(report.net, 4020)
        XCTAssertTrue(report.gap)
        XCTAssertEqual(next.report(directory: "/r/keep", interval: 3600, now: start + 180).net, 3020)
        let other = SpaceActivity(root: "/r", now: start + 150)
        XCTAssertEqual(other.restore(archive, scope: ["journal", "/r/skip"], fileSystemVolumeUUID: "another",
                                     eventID: 5, records: 4, allocated: 4000, preserveScopeHistory: true), .incompatible)
    }

    func testHistoryReaderDoesNotHoldWriterAndKeepsItsSnapshot() {
        let start = Date(timeIntervalSince1970: 360_000)
        let h = SpaceActivity(root: "/r", now: start)
        h.record(["/r/a": 5], source: .live, now: start + 1)
        let finished = DispatchSemaphore(value: 0)
        var launched = false
        let report = h.readReport(directory: "/r", interval: 7200, summaryOnly: false,
                                  now: start + 2, includeTrend: false) { _ in
            guard !launched else { return }
            launched = true
            DispatchQueue.global().async {
                h.record(["/r/a": 7], source: .live, now: start + 2)
                finished.signal()
            }
            XCTAssertEqual(finished.wait(timeout: .now() + 2), .success)
        }
        XCTAssertTrue(launched)
        XCTAssertEqual(report.net, 5)
        XCTAssertEqual(h.report(directory: "/r", interval: 7200, now: start + 2).net, 12)
    }

    func testConfirmedDeliveryClosesOnlyTheProbeInterval() {
        let start = Date(timeIntervalSince1970: 360_000)
        let h = SpaceActivity(root: "/r", now: start)
        h.noteDeliveryGap(since: start + 1, confirmedAt: nil)
        h.noteDeliveryGap(since: start + 2, confirmedAt: nil)
        h.markHistoryUnavailable(since: start + 7)
        h.noteDeliveryGap(since: start + 3, confirmedAt: start + 5)
        let read = h.timelineRead(now: start + 10)
        XCTAssertEqual(read.gaps.map(\.start), [start + 1, start + 7])
        XCTAssertEqual(read.gaps.map(\.end), [start + 5, start + 10])
        h.caughtUp(now: start + 12)
        let archive = h.archive(scope: [], eventID: 1, records: 1, allocated: 0, now: start + 20)
        let restored = SpaceActivity(root: "/r", now: start + 20)
        XCTAssertEqual(restored.restore(archive, scope: [], eventID: 1, records: 1, allocated: 0), .exact)
        XCTAssertEqual(restored.timelineRead(now: start + 40).gaps.map(\.end), [start + 5, start + 12])
    }

    func testLiveRateNeedsAContinuousMinuteEvenForMenuOnlyReports() throws {
        let start = Date(timeIntervalSince1970: 360_000)
        let h = SpaceActivity(root: "/r", now: start)
        func read(_ t: Double, summary: Bool = true) -> ActivityReport {
            h.report(directory: "/r", interval: 3600, summaryOnly: summary, now: start + t, includeTrend: false)
        }
        XCTAssertNil(read(59).rateWindowStart)
        XCTAssertEqual(read(60).rateWindowStart, start)
        XCTAssertEqual(read(60).rootRate, 0)
        h.noteDeliveryGap(since: start + 61, confirmedAt: nil)
        XCTAssertNil(read(125).rateWindowStart)
        h.noteDeliveryGap(since: start + 61, confirmedAt: start + 130)
        h.record(["/r/a": 120], source: .live, now: start + 161)
        XCTAssertNil(read(189).rateWindowStart)
        XCTAssertEqual(read(190).rateWindowStart, start + 130)
        XCTAssertEqual(read(190).rootRate, 2)
        XCTAssertTrue(read(190, summary: false).gap)
        XCTAssertEqual(read(190, summary: false).rateWindowStart, start + 130)
        let data = try JSONEncoder().encode(read(190))
        XCTAssertEqual(try JSONDecoder().decode(ActivityReport.self, from: data).rateWindowStart, start + 130)
        let saved = h.archive(scope: [], eventID: 1, records: 2, allocated: 120, now: start + 192)
        let resumed = SpaceActivity(root: "/r", now: start + 195)
        XCTAssertEqual(resumed.restore(saved, scope: [], eventID: 1, records: 2, allocated: 120), .exact)
        resumed.record(["/r/b": 20], source: .replay, now: start + 210)
        resumed.caughtUp(now: start + 215)
        XCTAssertTrue(resumed.verifyRestartReplay(now: start + 215))
        XCTAssertNil(resumed.report(directory: "/r", interval: 60, now: start + 265).rateWindowStart)
        XCTAssertEqual(resumed.report(directory: "/r", interval: 60, now: start + 275).rateWindowStart, start + 215)
    }

    func testPendingGapSnapshotMergesOnlyThroughReadTime() {
        let start = Date(timeIntervalSince1970: 360_000)
        let h = SpaceActivity(root: "/r", now: start)
        h.markHistoryUnavailable(since: start + 1)
        h.caughtUp(now: start + 4)
        h.markHistoryUnavailable(since: start + 3)
        let snapshot = h.timelineRead(now: start + 5)
        h.caughtUp(now: start + 8)
        XCTAssertEqual(snapshot.gaps.count, 1)
        XCTAssertEqual(snapshot.gaps.first?.start, start + 1)
        XCTAssertEqual(snapshot.gaps.first?.end, start + 5)
        XCTAssertEqual(h.timelineRead(now: start + 9).gaps.first?.end, start + 8)
    }

    func testRestrictedActivityBaselineGrowthShrinkAndRestore() throws {
        let start = Date(timeIntervalSince1970: 360_000)
        let h = SpaceActivity(root: "/r", now: start)
        let path = "/r/a/protected"
        h.observeRestricted(path: path, measured: 19600, indexed: 0, now: start + 1)
        h.observeRestricted(path: path, measured: 19600, indexed: 0, now: start + 2)
        XCTAssertEqual(h.persistenceRevision, 0)
        h.observeRestricted(path: path, measured: 29600, indexed: 0, now: start + 3)
        h.observeRestricted(path: path, measured: 25600, indexed: 0, now: start + 4)
        let report = h.report(directory: "/r/a", interval: 60, now: start + 10)
        XCTAssertEqual(report.children[path], 6000)
        XCTAssertEqual(report.sources["restricted"], 6000)
        XCTAssertEqual(report.correction, 0)
        XCTAssertEqual(report.rootSession, 6000)
        XCTAssertEqual(report.directoryRate, 600)
        XCTAssertEqual(report.rootRate, 600)
        XCTAssertEqual(report.trend?.points.map(\.deltaBytes), [10000, -4000])
        let archive = h.archive(scope: ["vol"], eventID: 5, records: 1, allocated: 0, now: start + 11)
        let restored = SpaceActivity(root: "/r", now: start + 12)
        restored.restore(archive, scope: ["vol"], eventID: 5, records: 1, allocated: 0)
        restored.observeRestricted(path: path, measured: 90000, indexed: 0, now: start + 13)
        let old = restored.report(directory: "/r", interval: 3600, now: start + 14)
        XCTAssertEqual(old.net, 6000)
        XCTAssertEqual(old.sources["restricted"], 6000)
        XCTAssertEqual(old.rootSession, 0)
    }

    func testRestrictedActivityIgnoresOptOutGapsClearAndOrdinaryOverlap() {
        let start = Date(timeIntervalSince1970: 360_000)
        let h = SpaceActivity(root: "/r", now: start)
        let path = "/r/a"
        h.observeRestricted(path: path, measured: 500, indexed: 100, now: start + 1)
        h.record([path + "/file": 50], source: .live, now: start + 2)
        h.observeRestricted(path: path, measured: 550, indexed: 150, now: start + 3)
        h.retainRestrictedBaselines([])
        h.observeRestricted(path: path, measured: 800, indexed: 150, now: start + 4)
        h.observeRestricted(path: path, measured: 1200, indexed: 150, now: start + 90)
        h.observeRestricted(path: "/other", measured: 100, indexed: 0, now: start + 91)
        XCTAssertEqual(h.report(directory: "/r", interval: 604_800, now: start + 92).net, 50)
        h.clear(now: start + 93)
        h.observeRestricted(path: path, measured: 2000, indexed: 150, now: start + 94)
        XCTAssertEqual(h.report(directory: "/r", interval: 604_800, now: start + 95).net, 0)
    }

    func testStoppedReadingsAreBoundToCheckpointAndNeverBecomeNewLiveSession() throws {
        let start = Date(timeIntervalSince1970: 360_000)
        let now = start + 7
        let live = SpaceActivity(root: "/r", now: start)
        live.record(["/r/d/a": 65536], source: .live, now: start + 1)
        let saved = live.archive(scope: ["vol"], eventID: 8, records: 3, allocated: 65536, now: now, stopped: true)
        let archive = try JSONDecoder().decode(ActivityArchive.self, from: JSONEncoder().encode(saved))
        for (stopped, id) in [(true, UInt64(8)), (false, 8), (true, 9)] {
            let copy = SpaceActivity(root: "/r", now: now)
            copy.restore(archive, scope: ["vol"], eventID: id, records: 3, allocated: 65536, stopped: stopped)
            let report = copy.report(directory: "/r/d", interval: 60, now: now)
            let expected: Int64 = stopped && id == 8 ? 65536 : 0
            XCTAssertEqual(report.net, expected)
            XCTAssertEqual(report.directoryRate, Double(expected) / 7)
            XCTAssertEqual(report.rootSession, expected)
            XCTAssertEqual(copy.shortHistoryAvailable, !stopped || id == 8)
            XCTAssertEqual(copy.report(directory: "/r", interval: 3600, now: now).net, 65536)
        }
    }

    func testPanKeepsRecentStepsAndCountsPartialBucketsOnce() {
        let start = Date(timeIntervalSince1970: 360_000)
        let activity = SpaceActivity(root: "/r", now: start)
        let now = start + 7_235
        for (offset, bytes) in [(1, 100), (3_603, 50), (7_146, 25), (7_185, 8), (7_207, -3), (7_234, 2)] {
            activity.record(["/r/log": Int64(bytes)], source: .live, now: start + Double(offset))
        }
        let history = activity.chartHistory(directory: "/r", now: now)
        let all = history.window(start...now).trend
        XCTAssertEqual(all.points.map(\.deltaBytes), [100, 50, 25, 8, -3, 2])
        XCTAssertEqual(all.points.last?.netBytes, 182)
        let live = history.window((now - 60)...now).trend
        XCTAssertEqual(live.points, activity.report(directory: "/r", interval: 60, now: now).trend?.points)
        let shifted = history.window((now - 60.5)...(now - 0.5)).trend
        XCTAssertEqual(shifted.points, live.points)
        XCTAssertEqual(history.window((now - 30)...now).trend.points.map(\.netBytes), [-3, -1])
        activity.clear(now: now)
        XCTAssertEqual(history.window(start...now).trend, all)
        XCTAssertTrue(activity.chartHistory(directory: "/r", now: now).window(start...now).trend.points.isEmpty)
    }

    func testChartKeepsGapsAndFadesTheScaleAcrossAnEdge() {
        let start = Date(timeIntervalSince1970: 360_000)
        let original = SpaceActivity(root: "/r", now: start)
        original.record(["/r/log": 100], source: .live, now: start + 2)
        let saved = original.archive(scope: ["disk"], eventID: 1, records: 1, allocated: 100, now: start + 8)
        let resumed = SpaceActivity(root: "/r", now: start + 15)
        resumed.restore(saved, scope: ["disk"], eventID: 1, records: 1, allocated: 100)
        resumed.record(["/r/log": 500], source: .live, now: start + 25)
        let history = resumed.chartHistory(directory: "/r", now: start + 40)
        let all = history.window(start...(start + 40)).trend
        XCTAssertEqual(all.points.map(\.netBytes), [100, 600])
        XCTAssertEqual(all.gaps, [(start + 8)..<(start + 15)])
        let before = history.window((start + 4.999)...(start + 24.999))
        let after = history.window((start + 5)...(start + 25))
        XCTAssertEqual(before.scale.upperBound, after.scale.upperBound, accuracy: 1)
        XCTAssertTrue(before.trend.points.isEmpty)
        XCTAssertEqual(after.trend.points.first?.netBytes, 500)
    }

    func testHistoricalTrendUsesRetainedResolutionAndClipsToWindow() {
        let hour = Date(timeIntervalSince1970: 360_000)
        let start = hour + 12
        let original = SpaceActivity(root: "/r", now: start)
        original.record(["/r/project/log": 4096], source: .live, now: start + 5)
        let archive = original.archive(scope: ["volume"], eventID: 3, records: 2, allocated: 4096, now: start + 30)
        let resumedAt = hour + 7200
        let resumed = SpaceActivity(root: "/r", now: resumedAt)
        resumed.restore(archive, scope: ["volume"], eventID: 3, records: 2, allocated: 4096)
        resumed.record(["/r/project/log": 1024], source: .live, now: resumedAt + 18)
        resumed.record(["/r/project/log": -512], source: .live, now: resumedAt + 27)
        resumed.record(["/r/project/log": 256], source: .live, now: resumedAt + 132)
        resumed.record(["/r/project/log": 512], source: .live, now: resumedAt + 170)
        let now = resumedAt + 180

        XCTAssertEqual(resumed.trendHistoryStart(now: now), start)
        let old = resumed.historicalTrend(directory: "/r/project", in: start...(hour + 3600), now: now)
        XCTAssertEqual(old.resolution, 3600)
        XCTAssertEqual(old.points, [ActivityTrendPoint(date: start + 5, deltaBytes: 4096, netBytes: 4096)])
        XCTAssertEqual(old.gaps, [(start + 30)..<(hour + 3600)])

        let minute = resumed.historicalTrend(directory: "/r/project", in: resumedAt...(resumedAt + 59), now: now)
        XCTAssertEqual(minute.resolution, 60)
        XCTAssertEqual(minute.points.map(\.date), [resumedAt + 18, resumedAt + 27])
        XCTAssertEqual(minute.points.map(\.netBytes), [1024, 512])
        let seconds = resumed.historicalTrend(directory: "/r/project", in: (resumedAt + 120)...(resumedAt + 150), now: now)
        XCTAssertEqual(seconds.resolution, 1)
        XCTAssertEqual(seconds.points, [ActivityTrendPoint(date: resumedAt + 132, deltaBytes: 256, netBytes: 256)])
        XCTAssertTrue(resumed.historicalTrend(directory: "/r/other", in: start...now, now: now).points.isEmpty)
    }

    func testTrendPreservesRealBucketSpacingAndOneChange() throws {
        let start = Date(timeIntervalSince1970: 3_600)
        let activity = SpaceActivity(root: "/r", now: start)
        activity.record(["/r/project/log": 4096], source: .live, now: start + 3)
        let single = try XCTUnwrap(activity.report(directory: "/r/project", interval: 60, now: start + 8).trend)
        XCTAssertEqual(single.from, start)
        XCTAssertEqual(single.through, start + 8)
        XCTAssertEqual(single.points, [ActivityTrendPoint(date: start + 3, deltaBytes: 4096, netBytes: 4096)])
        XCTAssertNil(activity.report(directory: "/r/other", interval: 60, now: start + 8).trend)

        activity.record(["/r/project/log": -1024], source: .live, now: start + 35)
        activity.record(["/r/project/log": 512], source: .live, now: start + 36)
        let spaced = try XCTUnwrap(activity.report(directory: "/r/project", interval: 60, now: start + 40).trend)
        XCTAssertEqual(spaced.points.map(\.date), [start + 3, start + 35, start + 36])
        XCTAssertEqual(spaced.points.map(\.netBytes), [4096, 3072, 3584])
    }

    func testTrendKeepsBothRunsInASharedMinuteAndMarksTheRestart() throws {
        let start = Date(timeIntervalSince1970: 3_600)
        let first = SpaceActivity(root: "/r", now: start)
        first.record(["/r/file": 4096], source: .live, now: start + 5)
        let archive = first.archive(scope: ["volume"], eventID: 3, records: 2, allocated: 4096, now: start + 8)
        let resumed = SpaceActivity(root: "/r", now: start + 15)
        resumed.restore(archive, scope: ["volume"], eventID: 3, records: 2, allocated: 4096)
        resumed.record(["/r/file": 512], source: .live, now: start + 22)
        XCTAssertEqual(resumed.report(directory: "/r", interval: 60, now: start + 60).rootSession, 512)
        let week = try XCTUnwrap(resumed.report(directory: "/r", interval: 7 * 86400, now: start + 90).trend)
        XCTAssertEqual(week.points.map(\.netBytes), [4096, 4608])
        XCTAssertEqual(week.gaps, [(start + 8)..<(start + 15)])
    }

    func testMoveRatesAndCorrectionSourcesUseCommittedDeltas() {
        let start = Date(timeIntervalSince1970: 3600)
        let h = SpaceActivity(root: "/r", now: start)
        h.record(["/r/A/x": -600, "/r/B/x": 600, "/r/B/y": 300], source: .live, now: start + 30)
        h.record(["/r/A/recovered": 1200], source: .coverage, now: start + 31)
        let r = h.report(directory: "/r", interval: 60, now: start + 60)
        XCTAssertEqual(r.net, 1500)
        XCTAssertEqual(r.children, ["/r/A": 600, "/r/B": 900])
        XCTAssertEqual(r.sources, ["coverage": 1200])
        XCTAssertEqual(r.rootRate, 5)
        XCTAssertEqual(h.report(directory: "/r/A", interval: 60, now: start + 60).directoryRate, -10)
        XCTAssertEqual(h.report(directory: "/r/A", interval: 604_800, now: start + 100).children["/r/A/x"], -600)
        XCTAssertEqual(h.report(directory: "/r", interval: 60, now: start + 100).rootRate, 0)
    }

    func testLongHistoryRestoresUnvisitedDirectoriesAndMarksCoverage() throws {
        let start = Date(timeIntervalSince1970: 3600 * 100)
        let h = SpaceActivity(root: "/r", now: start)
        h.record(["/r/new/deep/file": 4096], source: .live, now: start + 300)
        h.setIssues(["/r/private"], now: start + 310)
        let snap = h.archive(scope: ["volume"], eventID: 10, records: 4, allocated: 4096, now: start + 320)
        let loaded = try JSONDecoder().decode(ActivityArchive.self, from: JSONEncoder().encode(snap))
        let resumed = SpaceActivity(root: "/r", now: start + 5400)
        resumed.restore(loaded, scope: ["volume"], eventID: 10, records: 4, allocated: 4096)
        for days in [1, 7] {
            let result = resumed.report(directory: "/r/new", interval: Double(days * 86400), now: start + 5500)
            XCTAssertEqual(result.children, ["/r/new/deep": 4096])
            XCTAssertEqual(result.rootRate, 0)
            XCTAssertTrue(result.gap)
            XCTAssertFalse(result.incompleteCoverage)
            XCTAssertTrue(resumed.report(directory: "/r", interval: Double(days * 86400), now: start + 5500).incompleteCoverage)
        }
        resumed.clear(now: start + 5600)
        XCTAssertTrue(resumed.report(directory: "/r", interval: 86400, now: start + 5600).children.isEmpty)
    }

    func testHistorySurvivesAReplacedEventJournalOnTheSameVolume() throws {
        let start = Date(timeIntervalSince1970: 360_000)
        let first = SpaceActivity(root: "/r", now: start)
        first.record(["/r/file": 4096], source: .live, now: start + 5)
        let archive = first.archive(scope: ["old-journal", "/r/excluded"], fileSystemVolumeUUID: "volume",
                                    eventID: 10, records: 2, allocated: 4096, now: start + 8)
        let loaded = try JSONDecoder().decode(ActivityArchive.self, from: JSONEncoder().encode(archive))
        let resumed = SpaceActivity(root: "/r", now: start + 15)
        resumed.restore(loaded, scope: ["new-journal", "/r/excluded"], fileSystemVolumeUUID: "volume",
                        eventID: 10, records: 2, allocated: 4096)
        resumed.record(["/r/file": 16_384], source: .replay, now: start + 16)
        resumed.record(["/r/file": 8192], source: .recovery, now: start + 17)
        resumed.record(["/r/file": 512], source: .live, now: start + 20)

        let report = resumed.report(directory: "/r", interval: 86_400, now: start + 90)
        XCTAssertEqual(report.net, 4608)
        XCTAssertEqual(report.trend?.gaps.count, 1)
        let gap = try XCTUnwrap(report.trend?.gaps.first)
        XCTAssertEqual(gap.lowerBound, start + 8)
        XCTAssertGreaterThan(gap.upperBound, start + 15)

        resumed.caughtUp(now: start + 91)
        resumed.record(["/r/file": 128], source: .recovery, now: start + 95)
        XCTAssertEqual(resumed.report(directory: "/r", interval: 86_400, now: start + 100).net, 4736)
    }

    func testHistoryDoesNotFollowAnUnverifiedVolumeOrDifferentExclusions() {
        let start = Date(timeIntervalSince1970: 360_000)
        let days: Double = 86_400
        let scope = ["old-journal", "/r/excluded"]
        let newJournal = ["new-journal", "/r/excluded"]
        let first = SpaceActivity(root: "/r", now: start)
        first.record(["/r/file": 4096], source: .live, now: start + 5)
        let identified = first.archive(scope: scope, fileSystemVolumeUUID: "volume", eventID: 10, records: 2,
                                       allocated: 4096, now: start + 8)
        let legacy = first.archive(scope: scope, eventID: 10, records: 2, allocated: 4096, now: start + 8)
        let rejected: [(ActivityArchive, [String], String?)] = [
            (identified, scope, "different-volume"),
            (identified, ["new-journal", "/r/other-exclusion"], "volume"),
            (identified, newJournal, nil),
            (legacy, newJournal, "volume"),
        ]
        for (archive, resumeScope, volume) in rejected {
            let resumed = SpaceActivity(root: "/r", now: start + 15)
            resumed.restore(archive, scope: resumeScope, fileSystemVolumeUUID: volume,
                            eventID: 10, records: 2, allocated: 4096)
            XCTAssertEqual(resumed.report(directory: "/r", interval: days, now: start + 90).net, 0)
        }

        let upgraded = SpaceActivity(root: "/r", now: start + 15)
        upgraded.restore(legacy, scope: scope, fileSystemVolumeUUID: "volume", eventID: 10, records: 2, allocated: 4096)
        XCTAssertEqual(upgraded.report(directory: "/r", interval: days, now: start + 90).net, 4096)
    }

    func testDelayedOfflineWriteDoesNotRaiseLiveRate() {
        let start = Int64(Date().timeIntervalSince1970) - 10
        let history = SpaceActivity(root: "/r", now: Date(timeIntervalSince1970: Double(start)))
        func record(_ path: String, inode: UInt64, kind: ItemKind = .file, bytes: UInt64, modified: Int64) -> FileMetadata {
            FileMetadata(path: path, name: "", identity: FileIdentity(deviceID: 1, fileID: inode),
                         physicalDeviceID: 1, kind: kind, logicalSize: bytes, allocatedSize: bytes, dataAllocatedSize: bytes,
                         linkCount: 1, cloneID: nil, cloneReferenceCount: 1, flags: 0, extendedFlags: 0,
                         modificationSeconds: modified, modificationNanoseconds: 0)
        }
        let store = IndexStore(rootPath: "/r", records: [
            record("/r", inode: 1, kind: .directory, bytes: 0, modified: start - 4),
            record("/r/offline", inode: 2, bytes: 4096, modified: start - 4),
            record("/r/live", inode: 3, bytes: 4096, modified: start - 4)
        ])
        store.activity = history
        let batch = store.beginActivityBatch(source: .live)
        XCTAssertTrue(store.apply(record("/r/offline", inode: 2, bytes: 8192, modified: start - 1)))
        XCTAssertTrue(store.apply(record("/r/live", inode: 3, bytes: 12_288, modified: start + 1)))
        store.finishActivityBatch(batch)
        let now = Date(timeIntervalSince1970: Double(start) + 20)
        let report = history.report(directory: "/r", interval: 60, now: now)
        XCTAssertEqual(report.children, ["/r/offline": 4096, "/r/live": 8192])
        XCTAssertEqual(report.sources, ["replay": 4096])
        XCTAssertEqual(report.rootRate, 8192 / 20)
    }

    func testDayAndWeekUseDistinctHistoricalWindows() {
        let start = Date(timeIntervalSince1970: 120 * 86400)
        let activity = SpaceActivity(root: "/r", now: start)
        activity.record(["/r/A/older": 20], source: .live, now: start + 60)
        activity.record(["/r/B/later": 30], source: .live, now: start + 2 * 86400 + 3600)
        let now = start + 3 * 86400
        XCTAssertEqual(activity.report(directory: "/r", interval: 86400, now: now).children, ["/r/B": 30])
        XCTAssertEqual(activity.report(directory: "/r", interval: 7 * 86400, now: now).children, ["/r/A": 20, "/r/B": 30])
        XCTAssertEqual(activity.report(directory: "/r", interval: 60, now: now).rootRate, 0)
    }

    func testCompactionPreservesPriorityAncestorsAndCorrections() throws {
        let root = "/资料"
        var bucket = ActivityBucket()
        let entries: [String: Int64] = [
            root: 10, root + "/甲": 1, root + "/乙": -1, root + "/甲/目录": 2,
            root + "/甲/目录/大": .min, root + "/乙/a": -99, root + "/乙/b": 99
        ]
        for (path, bytes) in entries { bucket.add(path, bytes: bytes, source: .replay) }
        for i in 0..<20 { bucket.add(root + "/甲/小-\(i)", bytes: 3, source: .live) }
        let encoded = try JSONEncoder().encode(bucket)
        bucket = try JSONDecoder().decode(ActivityBucket.self, from: encoded)
        bucket.compact(root: root, limit: 6)
        let expected = entries.filter { $0.key != root + "/乙/b" }
        XCTAssertEqual(bucket.paths, expected)
        XCTAssertEqual(bucket.sources[ActivitySource.replay.rawValue], expected)
        XCTAssertEqual(bucket.children(of: root + "/甲"), [root + "/甲/目录"])
        XCTAssertEqual(bucket.children(of: root + "/乙"), [root + "/乙/a"])
        XCTAssertTrue(bucket.limited)
    }

    func testSparseOverflowKeepsRootAndLargeBranchesWithoutInventingDeletions() {
        let now = Date()
        let activity = SpaceActivity(root: "/r", now: now)
        var updates: [String: Int64] = [:]
        for i in 0..<3000 { updates["/r/noise/item-\(i)"] = 1 }
        updates["/r/large/nested/file"] = 1_000_000
        activity.record(updates, source: .live, now: now)
        let root = activity.report(directory: "/r", interval: 86400, now: now)
        XCTAssertEqual(root.net, 1_003_000)
        XCTAssertEqual(root.children, ["/r/noise": 3000, "/r/large": 1_000_000])
        XCTAssertTrue(root.limited)
        XCTAssertEqual(activity.report(directory: "/r/large", interval: 86400, now: now).children,
                       ["/r/large/nested": 1_000_000])
        XCTAssertTrue(activity.report(directory: "/r/noise", interval: 86400, now: now).children.values.allSatisfy { $0 > 0 })
    }

    func testWideDirectoryStreamsBoundedBatchesAndMatchesSerialScan() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("scan-chunks-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for i in 0..<1040 { try Data().write(to: root.appendingPathComponent("entry-\(i)")) }
        for i in 0..<24 {
            let child = root.appendingPathComponent("child-\(i)")
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
            try Data("nested".utf8).write(to: child.appendingPathComponent("file"))
        }
        var scanner = DirectoryScanner()
        var reference: [String: FileMetadata]?
        for workers in [1, 2, 4] {
            scanner.workers = workers
            let store = IndexStore(rootPath: root.path)
            var chunks = [Int]()
            var completed = Set<String>()
            store.beginReplaceAll()
            let result = try scanner.scan(root: root.path, onRoot: { _ = store.appendInitial($0) },
                                          onDirectoryFinished: { path in
                XCTAssertTrue(completed.insert(path).inserted)
                store.finishScanningDirectory(path)
            }) { batch, path in
                XCTAssertFalse(completed.contains(path))
                if path == root.path { chunks.append(batch.count) }
                store.appendInitialBatch(batch, parentPath: path)
            }
            XCTAssertTrue(result.issues.isEmpty)
            XCTAssertGreaterThan(chunks.count, 1)
            XCTAssertLessThanOrEqual(chunks.max() ?? 0, 1024)
            XCTAssertEqual(chunks.reduce(0, +), 1064)
            XCTAssertEqual(completed.count, 25)
            XCTAssertEqual(store.pendingScanDirectoryPaths, 0)
            XCTAssertEqual(store.recordCount, 1089)
            if let reference { XCTAssertEqual(store.records, reference) } else { reference = store.records }
        }
    }

    func testUnrelatedExtendedFlagsAreNotSharingEvidence() {
        XCTAssertFalse(FileMetadata.mayShareAllocation(linkCount: 1, cloneCount: 1,
                                                       flags: UInt64(EF_NO_XATTRS | EF_IS_SPARSE)))
        XCTAssertTrue(FileMetadata.mayShareAllocation(linkCount: 1, cloneCount: 1,
                                                      flags: UInt64(EF_MAY_SHARE_BLOCKS)))
        XCTAssertTrue(FileMetadata.mayShareAllocation(linkCount: 2, cloneCount: 1, flags: 0))
        XCTAssertTrue(FileMetadata.mayShareAllocation(linkCount: 1, cloneCount: 2, flags: 0))
    }

    func testLargeRemovalKeepsSharedAmountAtItsDirectoryOwner() {
        let root = "/r", folder = "/r/copies"
        func row(_ path: String, inode: UInt64, bytes: UInt64 = 0, clones: UInt32 = 1) -> FileMetadata {
            FileMetadata(path: path, identity: .init(deviceID: 1, fileID: inode), physicalDeviceID: 1,
                         kind: bytes == 0 ? .directory : .file, logicalSize: bytes, allocatedSize: bytes,
                         dataAllocatedSize: bytes, linkCount: 1, cloneID: nil, cloneReferenceCount: clones,
                         flags: 0, extendedFlags: UInt64(EF_NO_XATTRS), modificationSeconds: 0, modificationNanoseconds: 0)
        }
        let records = [row(root, inode: 1), row(folder, inode: 2)] + (0..<260).map { index in
            row(folder + "/f" + String(index), inode: UInt64(index + 3), bytes: 4096, clones: index < 2 ? 3 : 1)
        }
        let store = IndexStore(rootPath: root, records: records)
        let history = SpaceActivity(root: root)
        store.activity = history
        XCTAssertTrue(store.remove(at: folder))
        let report = history.report(directory: root, interval: 604_800)
        XCTAssertEqual(report.net, -260 * 4096)
        XCTAssertEqual(report.children[folder], report.net)
        XCTAssertEqual(report.possiblySharedAllocationDelta, -8192)
        XCTAssertEqual(history.report(directory: folder, interval: 604_800).possiblySharedAllocationDelta, -8192)
    }

    func testAPFSCloneRemovalFreesNothingWhileTheOriginalExists() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("activity-clone-" + UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let original = dir.appendingPathComponent("original")
        let parent = dir.appendingPathComponent("copies")
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let copy = parent.appendingPathComponent("copy")
        try Data(repeating: 0x37, count: 8 << 20).write(to: original)
        let handle = try FileHandle(forWritingTo: original)
        try handle.synchronize()
        try handle.close()
        guard clonefile(original.path, copy.path, 0) == 0 else { throw XCTSkip("clonefile unavailable on test volume") }
        let scanner = DirectoryScanner()
        let clone = try XCTUnwrap(scanner.metadata(at: copy.path))
        XCTAssertEqual(try FileSpaceDetail.read(clone).privateBytes, 0)
        let store = IndexStore(rootPath: dir.path, records: try scanner.scan(root: dir.path).records)
        let history = SpaceActivity(root: store.rootPath)
        store.activity = history
        try fm.removeItem(at: parent)
        XCTAssertTrue(store.remove(at: PathRules.normalize(parent.path)))
        let report = history.report(directory: store.rootPath, interval: 604_800)
        XCTAssertEqual(report.net, 0)
        let byPath = history.report(directory: store.rootPath, interval: 604_800, byPath: true)
        XCTAssertEqual(byPath.net, -Int64(clone.allocatedSize))
        XCTAssertEqual(report.possiblySharedAllocationDelta, byPath.net)
        XCTAssertEqual(report.correction, 0)
        let surviving = try XCTUnwrap(scanner.metadata(at: original.path))
        XCTAssertEqual(surviving.allocatedSize, clone.allocatedSize)
        XCTAssertEqual(try FileSpaceDetail.read(surviving).privateBytes, clone.allocatedSize)
    }

    func testAPFSPrivateBytesAfterCloneWriteAndExternalHardLink() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("activity-apfs-" + UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let original = dir.appendingPathComponent("original"), copy = dir.appendingPathComponent("copy")
        let content = Data(repeating: 0x37, count: 8 << 20)
        try content.write(to: original)
        func sync(_ url: URL) throws {
            let file = try FileHandle(forWritingTo: url)
            try file.synchronize()
            try file.close()
        }
        try sync(original)
        let scanner = DirectoryScanner()
        let a = try XCTUnwrap(scanner.metadata(at: original.path))
        guard clonefile(original.path, copy.path, 0) == 0 else { throw XCTSkip("clonefile unavailable on test volume") }
        let b = try XCTUnwrap(scanner.metadata(at: copy.path))
        XCTAssertEqual(try FileSpaceDetail.read(a).privateBytes, 0)
        XCTAssertEqual(try FileSpaceDetail.read(b).privateBytes, 0)
        let writer = try FileHandle(forWritingTo: copy)
        try writer.write(contentsOf: Data(repeating: 0x41, count: 1 << 20))
        try writer.synchronize()
        try writer.close()
        let part = try FileSpaceDetail.read(a)
        XCTAssertGreaterThanOrEqual(part.freeable, 1 << 20)
        XCTAssertLessThan(part.freeable, part.allocated)
        XCTAssertGreaterThan(try FileSpaceDetail.read(b).freeable, 0)
        try fm.linkItem(at: copy, to: dir.appendingPathComponent("other-link"))
        XCTAssertEqual(try FileSpaceDetail.read(b).freeable, 0)
        try fm.removeItem(at: copy)
        try Data("replacement".utf8).write(to: copy)
        XCTAssertThrowsError(try FileSpaceDetail.read(b))
    }
}

extension ActivityTests {
    func testFirstGesturePreviewsExistingSamplesBeforeHistoryArrives() throws {
        let start = Date(timeIntervalSince1970: 360_000)
        let history = SpaceActivity(root: "/r", now: start)
        history.record(["/r/a": 120], source: .live, now: start + 10)
        history.record(["/r/b": -40], source: .live, now: start + 30)
        let live = try XCTUnwrap(history.report(directory: "/r", interval: 60, now: start + 50).trend)
        let zoom = live.preview(in: (start + 20)...(start + 45)).trend
        XCTAssertEqual(zoom.points.map(\.netBytes), [-40])
        XCTAssertEqual(zoom.resolution, 1)
        let pan = live.preview(in: (start - 10)...(start + 40)).trend
        XCTAssertEqual(pan.points.map(\.netBytes), [120, 80])
        XCTAssertEqual(pan.gaps, [(start - 10)..<start])
    }

    func testDynamicCoverageAndInodeChangesResetRestrictedBaseline() {
        let start = Date(timeIntervalSince1970: 360_000)
        let h = SpaceActivity(root: "/r", now: start)
        func sample(_ t: Double, _ bytes: Int64, _ generation: UInt64?, _ inode: UInt64 = 11) {
            h.observeRestricted(path: "/r/new", measured: bytes, indexed: 0,
                                inode: inode, partialGeneration: generation, now: start + t)
        }
        sample(1, 5000, nil)
        sample(2, 100, 1)
        sample(3, 125, 1)
        sample(4, 300, 2)
        sample(5, 7000, nil)
        sample(6, 1, nil, 12)
        XCTAssertEqual(h.report(directory: "/r", interval: 604_800, now: start + 7).net, 25)
    }
}

extension ActivityTests {
    func testRecoveredAccessOnlyRecordsGrowthBeyondTheSupplement() throws {
        for (measured, partial, fullScan, expected) in [
            (131072, false, false, 0), (114688, false, false, 16384),
            (8192, true, false, 0), (131072, false, true, 0), (8192, true, true, 0)
        ] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let folder = root.appendingPathComponent("parent/denied")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let scanner = DirectoryScanner()
            let store = IndexStore(rootPath: root.path, records: try scanner.scan(root: root.path).records)
            let activity = SpaceActivity(root: root.path)
            store.activity = activity
            store.recordScanCoverage(excludedPaths: [], issues: [.init(path: folder.path, code: EACCES)], since: 1)
            let inode = try XCTUnwrap(store.record(at: folder.path)).identity.fileID
            activity.observeRestricted(path: folder.path, measured: Int64(measured), indexed: 0,
                                       inode: inode, partialGeneration: partial ? 1 : nil)
            try Data(repeating: 42, count: 131072).write(to: folder.appendingPathComponent("file"))
            let replacement = IndexStore(rootPath: root.path, records: try scanner.scan(root: root.path).records)
            let batch = store.beginActivityBatch(source: .coverage)
            if fullScan { store.takeContents(from: replacement) }
            else { XCTAssertTrue(store.reconcileSubtree(from: replacement, at: folder.path)) }
            store.recordScanCoverage(excludedPaths: [], issues: [], since: 2)
            store.finishActivityBatch(batch)
            let report = activity.report(directory: root.path, interval: 604_800)
            XCTAssertEqual(report.net, Int64(expected))
            XCTAssertEqual(report.correction, Int64(expected))
            XCTAssertEqual(store.totals(at: folder.path)?.allocatedSize, 131072)
        }
    }
}

extension ActivityTests {
    func testDirectoryChangesFindOffsettingBranchesAndAvoidDoubleCounting() {
        let start = Date(timeIntervalSince1970: 360_000)
        let history = SpaceActivity(root: "/r", now: start)
        let paths = ["", "/a", "/a/mid", "/a/mid/leaf", "/a/side", "/a/offset",
                     "/a/offset/up", "/a/offset/down", "/b", "/b/plus", "/b/minus",
                     "/small", "/small/up", "/small/down", "/sum", "/sum/one", "/sum/two",
                     "/lost", "/lost/sub", "/protected", "/protected/stale", "/file"]
        let store = IndexStore(rootPath: "/r", records: paths.enumerated().map { index, path in
            FileMetadata(path: "/r" + path, name: "", identity: FileIdentity(deviceID: 1, fileID: UInt64(index + 1)),
                         physicalDeviceID: 1, kind: path == "/file" ? .file : .directory, logicalSize: 0,
                         allocatedSize: 0, dataAllocatedSize: 0, linkCount: 1, cloneID: nil, cloneReferenceCount: 1,
                         flags: 0, extendedFlags: 0, modificationSeconds: 0, modificationNanoseconds: 0)
        })
        history.record(["/r/a/mid/leaf/f": 120, "/r/a/side/f": 100, "/r/a/offset/up/f": 991,
                        "/r/b/plus/f": 300, "/r/small/up/f": 555, "/r/sum/one/f": 60, "/r/sum/two/f": 60,
                        "/r/lost/sub/f": -200, "/r/protected/stale/f": 105, "/r/file": 800, "/r/deleted/f": -500],
                       source: .live, now: start + 55)
        history.record(["/r/b/minus/f": -300, "/r/small/down/f": -456, "/r/a/offset/down/f": -991],
                       source: .live, now: start + 65)
        store.recordScanCoverage(excludedPaths: [], issues: [.init(path: "/r/protected", code: EACCES)], since: 1)
        let expected: [String: Int64] = ["/r/a/mid/leaf": 120, "/r/a/side": 100, "/r/sum": 120,
                                         "/r/lost/sub": -200, "/r/protected": 105, "/r": 800,
                                         "/r/a/offset/up": 991, "/r/a/offset/down": -991,
                                         "/r/b/plus": 300, "/r/b/minus": -300,
                                         "/r/small/up": 555, "/r/small/down": -456]
        for interval: TimeInterval in [60, 300, 900, 1800, 3600, 43200, 604_800] {
            let window = history.directoryWindow(directory: "/r", interval: interval, now: start + 70)
            let rows = window.locate(in: store, minimum: 100)
            XCTAssertEqual(rows.mapValues(\.delta), expected)
            XCTAssertNil(rows["/r/file"])
            XCTAssertEqual(rows["/r"]?.remainingTotals?.fileCount, 1)
            XCTAssertNil(rows["/r/protected/stale"])
            XCTAssertEqual(window.net - rows.values.reduce(0) { $0 + $1.delta }, -500)
            let any = window.locate(in: store, minimum: 0)
            XCTAssertEqual(any["/r/sum/one"]?.delta, 60)
            XCTAssertNil(any["/r/b"])
            let limited = window.locate(in: store, minimum: 100, smart: false, maxDepth: 2)
            XCTAssertEqual(limited["/r/a/mid"]?.delta, 120)
            XCTAssertNil(limited["/r/a/mid/leaf"])
            XCTAssertNil(limited["/r/a/offset"])
        }
        let inside = history.directoryWindow(directory: "/r/b", interval: 60, now: start + 70)
        XCTAssertEqual(inside.locate(in: store, minimum: 0).mapValues(\.delta), ["/r/b/plus": 300, "/r/b/minus": -300])
        let denied = history.directoryWindow(directory: "/r/protected", interval: 604_800, now: start + 70)
        XCTAssertTrue(denied.locate(in: store, minimum: 0).isEmpty)
        let later = history.directoryWindow(directory: "/r", interval: 60, now: start + 120)
        XCTAssertEqual(later.locate(in: store, minimum: 100)["/r/b/minus"]?.delta, -300)

        let move = SpaceActivity(root: "/r", now: start)
        move.record(["/r/a/offset/up/f": 200, "/r/a/offset/down/f": -200], source: .live, now: start + 1)
        let sameBatch = move.directoryWindow(directory: "/r", interval: 60, now: start + 2)
        XCTAssertEqual(sameBatch.locate(in: store, minimum: 100).mapValues(\.delta),
                       ["/r/a/offset/up": 200, "/r/a/offset/down": -200])
        let spread = SpaceActivity(root: "/r", now: start)
        spread.record(["/r/a/mid/leaf/f": 120, "/r/a/side/f": 80, "/r/a/offset/up/f": 70], source: .live, now: start + 1)
        let dispersed = spread.directoryWindow(directory: "/r", interval: 60, now: start + 2)
        XCTAssertEqual(dispersed.locate(in: store, minimum: 100).mapValues(\.delta), ["/r/a": 270])
        XCTAssertEqual(dispersed.locate(in: store, minimum: 100, smart: false).mapValues(\.delta),
                       ["/r/a/mid/leaf": 120, "/r/a": 150])

        // One qualifying child used to hide all of its smaller siblings.
        let mixed = SpaceActivity(root: "/r", now: start)
        mixed.record(["/r/a/mid/leaf/f": 110, "/r/a/mid/direct": 160, "/r/a/side/f": 95,
                      "/r/a/offset/up/f": 95, "/r/a/direct": -50, "/r/lost/sub/f": -125,
                      "/r/lost/direct": -105, "/r/file": 35], source: .live, now: start + 1)
        let branch = mixed.directoryWindow(directory: "/r", interval: 3600, now: start + 2)
        let leaves = branch.locate(in: store, minimum: 100)
        XCTAssertEqual(leaves.mapValues(\.delta), ["/r/a/mid/leaf": 110, "/r/lost/sub": -125,
                                                   "/r/a/mid": 160, "/r/a": 140, "/r/lost": -105])
        XCTAssertEqual(branch.net - leaves.values.reduce(0) { $0 + $1.delta }, 35)
        let inner = mixed.directoryWindow(directory: "/r/a", interval: 3600, now: start + 2)
        XCTAssertEqual(inner.locate(in: store, minimum: 100).mapValues(\.delta),
                       ["/r/a/mid/leaf": 110, "/r/a/mid": 160])
    }

    func testRapidCacheTracksBucketEditsExpiryAndScope() {
        let start = Date(timeIntervalSince1970: 360_000)
        let history = SpaceActivity(root: "/r", now: start)
        func net(_ path: String, _ second: Double) -> Int64 {
            history.directoryWindow(directory: path, interval: 60, now: start + second).net
        }
        history.record(["/r/a/f": 120], source: .live, now: start + 1)
        history.record(["/r/b/f": -80], source: .live, now: start + 2)
        XCTAssertEqual(net("/r", 2), 40)
        XCTAssertEqual(net("/r/a", 2), 120)
        history.record(["/r/a/g": -40, "/r/b/g": 40], source: .live, now: start + 2)
        XCTAssertEqual(net("/r", 2), 40)
        XCTAssertEqual(net("/r/a", 2), 80)
        XCTAssertEqual(net("/r/b", 2), -40)
        history.record(["/r/a/f": 20], source: .live, now: start + 1)
        XCTAssertEqual(net("/r", 2), 60)
        XCTAssertEqual(net("/r", 61), -80)
        XCTAssertEqual(net("/r", 62), 0)
        history.clear(now: start + 63)
        XCTAssertEqual(net("/r/a", 63), 0)
    }

    func testRapidCachedLookupsFollowMovesRecreationAndCoverage() throws {
        let start = Date(timeIntervalSince1970: 360_000)
        let history = SpaceActivity(root: "/r", now: start)
        func item(_ path: String, _ inode: UInt64, _ bytes: UInt64 = 0) -> FileMetadata {
            FileMetadata(path: path, name: PathRules.name(of: path), identity: FileIdentity(deviceID: 1, fileID: inode),
                         physicalDeviceID: 1, kind: bytes == 0 ? .directory : .file, logicalSize: bytes,
                         allocatedSize: bytes, dataAllocatedSize: bytes, linkCount: 1, cloneID: nil, cloneReferenceCount: 1,
                         flags: 0, extendedFlags: 0, modificationSeconds: 0, modificationNanoseconds: 0)
        }
        let store = IndexStore(rootPath: "/r", records: [item("/r", 1), item("/r/a", 2), item("/r/a/f", 3, 50)])
        history.record(["/r/a/f": 50, "/r/a/g": 130], source: .live, now: start + 1)
        let window = history.directoryWindow(directory: "/r/a", interval: 60, now: start + 2)
        func row() -> DirectoryActivityWindow.Entry? { window.locate(in: store, minimum: 0)["/r/a"] }
        XCTAssertEqual(store.activityDirectoryRows(["/r/a"]).first?.totals?.allocatedSize, 50)
        XCTAssertEqual(row()?.delta, 50)
        XCTAssertEqual(row()?.remainingTotals?.allocatedSize, 50)
        XCTAssertTrue(store.move(from: "/r/a/f", to: "/r/a/g", metadata: item("/r/a/g", 3, 50)))
        XCTAssertEqual(row()?.delta, 130)
        XCTAssertTrue(store.remove(at: "/r/a/g"))
        XCTAssertNil(row())
        XCTAssertTrue(store.apply(item("/r/a/g", 4, 70)))
        XCTAssertEqual(row()?.remainingTotals?.allocatedSize, 70)
        XCTAssertTrue(store.apply(item("/r/a/g", 4, 90)))
        XCTAssertEqual(row()?.remainingTotals?.allocatedSize, 90)
        XCTAssertEqual(store.activityDirectoryRows(["/r/a"]).first?.totals?.allocatedSize, 90)
        store.recordScanCoverage(excludedPaths: [], issues: [.init(path: "/r/a", code: EACCES)], since: 1)
        XCTAssertNil(row())
    }

    func testRapidWindowIncludesImplicitBranchesExactlyOnceAfterArchiveRestore() throws {
        var bucket = ActivityBucket()
        bucket.add("/r/a/b/up", bytes: 120, source: .live)
        bucket.add("/r/a/b/down", bytes: -120, source: .live)
        for var copy in [bucket, try JSONDecoder().decode(ActivityBucket.self, from: JSONEncoder().encode(bucket))] {
            XCTAssertEqual(copy.children(of: "/r"), ["/r/a"])
            XCTAssertEqual(copy.children(of: "/r/a"), ["/r/a/b"])
            XCTAssertNil(copy.paths["/r/a/b"])
            copy.add("/r/a/b", bytes: 10, source: .live)
            copy.add("/r/a", bytes: 10, source: .live)
            XCTAssertEqual(copy.children(of: "/r"), ["/r/a"])
            XCTAssertEqual(copy.children(of: "/r/a"), ["/r/a/b"])
            XCTAssertEqual(copy.children(of: "/r/a/b").count, 2)
        }
    }

    func testRapidScopeKeepsTheSameMinimumAndDoesNotReturnSiblingRows() {
        let start = Date(timeIntervalSince1970: 360_000)
        let history = SpaceActivity(root: "/r", now: start)
        let paths = ["/r", "/r/a", "/r/a/sub", "/r/a/sub/large", "/r/a/sub/small",
                     "/r/a/first", "/r/a/second", "/r/a/third", "/r/a/sub/large/item"]
        let store = IndexStore(rootPath: "/r", records: paths.enumerated().map { index, path in
            FileMetadata(path: path, name: PathRules.name(of: path), identity: FileIdentity(deviceID: 1, fileID: UInt64(index + 1)),
                         physicalDeviceID: 1, kind: index < 4 ? .directory : .file, logicalSize: 0,
                         allocatedSize: 0, dataAllocatedSize: 0, linkCount: 1, cloneID: nil, cloneReferenceCount: 1,
                         flags: 0, extendedFlags: 0, modificationSeconds: 0, modificationNanoseconds: 0)
        })
        history.record(["/r/a/sub/large/item": -700, "/r/a/sub/small": 15, "/r/a/first": 80,
                        "/r/a/second": 70, "/r/a/third": -40, "/r/a": 25], source: .live, now: start + 1)
        let window = history.directoryWindow(directory: "/r", interval: 60, now: start + 2)
        let entries = window.locate(in: store, minimum: 100)
        XCTAssertEqual(entries.mapValues(\.delta), ["/r/a": 150, "/r/a/sub/large": -700])
        let inside = history.directoryWindow(directory: "/r/a", interval: 60, now: start + 2)
        XCTAssertEqual(inside.locate(in: store, minimum: 100).mapValues(\.delta), ["/r/a": 110, "/r/a/sub/large": -700])
        XCTAssertEqual(inside.locate(in: store, minimum: 200).mapValues(\.delta), ["/r/a/sub/large": -700])
        XCTAssertEqual(entries["/r/a"]?.remainingTotals?.fileCount, 4)
    }

    func testRapidFilesBelongToOneDirectoryAfterNavigation() {
        let start = Date(timeIntervalSince1970: 360_000)
        let history = SpaceActivity(root: "/r", now: start)
        let names = ["", "/v", "/v/lib", "/v/res", "/v/more", "/v/bin", "/v/lib/a",
                     "/v/res/one", "/v/more/two", "/v/small", "/v/shrunk", "/a", "/b"]
        let store = IndexStore(rootPath: "/r", records: names.enumerated().map { i, name in
            FileMetadata(path: "/r" + name, name: PathRules.name(of: "/r" + name),
                         identity: FileIdentity(deviceID: 1, fileID: UInt64(i + 1)), physicalDeviceID: 1,
                         kind: i < 5 ? .directory : .file, logicalSize: 200, allocatedSize: 80,
                         dataAllocatedSize: 80, linkCount: 1, cloneID: nil, cloneReferenceCount: 1,
                         flags: 0, extendedFlags: 0, modificationSeconds: 0, modificationNanoseconds: 0)
        })
        history.record(["/r/v/bin": 542, "/r/v/lib/a": 110, "/r/v/res/one": 70, "/r/v/more/two": 60,
                        "/r/v/small": 5, "/r/v/shrunk": -100, "/r/a": 80, "/r/b": 30],
                       source: .live, now: start + 1)
        let window = history.directoryWindow(directory: "/r", interval: 60, now: start + 2)
        let rows = window.locate(in: store, minimum: 100)
        XCTAssertEqual(rows.mapValues(\.delta), ["/r/v/lib": 110, "/r/v": 577, "/r": 110])
        XCTAssertEqual(rows["/r/v"]?.remainingTotals?.allocatedSize, 400)
        XCTAssertEqual(rows["/r/v"]?.remainingTotals?.logicalSize, 1000)
        XCTAssertEqual(rows["/r/v"]?.remainingTotals?.fileCount, 5)
        XCTAssertEqual(rows["/r"]?.remainingTotals?.fileCount, 2)
        let nested = history.directoryWindow(directory: "/r/v", interval: 60, now: start + 2)
        XCTAssertEqual(nested.locate(in: store, minimum: 100).mapValues(\.delta),
                       ["/r/v": 447, "/r/v/lib": 110])
        XCTAssertEqual(nested.net, 687)
        XCTAssertEqual(history.directoryWindow(directory: "/r/v/lib", interval: 60, now: start + 2)
            .locate(in: store, minimum: 100).mapValues(\.delta), ["/r/v/lib": 110])
        let all = window.locate(in: store, minimum: 0)
        XCTAssertEqual(all.mapValues(\.delta), ["/r": 110, "/r/v": 447, "/r/v/lib": 110,
                                               "/r/v/res": 70, "/r/v/more": 60])
        XCTAssertEqual(all.values.reduce(0) { $0 + $1.delta }, window.net)
        let limited = window.locate(in: store, minimum: 100, smart: false, maxDepth: 1)
        XCTAssertEqual(limited["/r/v"]?.delta, 687)
        XCTAssertNil(limited["/r/v/bin"])

        let spread = SpaceActivity(root: "/r", now: start)
        spread.record(["/r/v/lib/a": 110, "/r/v/res/one": 70, "/r/v/more/two": 60],
                      source: .live, now: start + 1)
        let smart = spread.directoryWindow(directory: "/r", interval: 60, now: start + 2)
        XCTAssertEqual(smart.locate(in: store, minimum: 100).mapValues(\.delta), ["/r/v": 240])
        XCTAssertEqual(smart.locate(in: store, minimum: 100, smart: false).mapValues(\.delta),
                       ["/r/v/lib": 110, "/r/v": 130])
    }
}

extension ActivityTests {
    func testTransientPeakSurvivesArchiveAndRestart() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let activity = SpaceActivity(root: "/r", now: start)
        let end = start + 7 * 86400
        for (offset, delta) in [(600, 20), (900, 10), (1200, -30), (8000, 5)] {
            activity.record(["/r/d/f": Int64(delta)], source: .live, now: start + Double(offset))
        }
        let snapshot = activity.archive(scope: [], eventID: 1, records: 1, allocated: 5, now: end, stopped: true)
        let restored = SpaceActivity(root: "/r", now: end)
        restored.restore(try JSONDecoder().decode(ActivityArchive.self, from: JSONEncoder().encode(snapshot)),
                         scope: [], eventID: 1, records: 1, allocated: 5, stopped: true)
        let week = try XCTUnwrap(restored.report(directory: "/r/d", interval: 604800, now: end).trend)
        XCTAssertEqual(week.from, start)
        XCTAssertEqual(week.points.map(\.netBytes), [20, 30, 0, 5])
        XCTAssertEqual(week.points, restored.chartHistory(directory: "/r/d", now: end).window(start...end).trend.points)
        XCTAssertNil(restored.report(directory: "/r/d", interval: 604800, now: end, includeTrend: false).trend)
    }

    func testDenseDetailPreservesExtremaAndInvalidatesLiveCache() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let activity = SpaceActivity(root: "/r", now: start)
        for i in 1...3500 {
            let delta: Int64 = i == 1700 ? 10000 : i == 1701 ? -10000 : i.isMultiple(of: 2) ? 1 : -1
            activity.record(["/r/a/b/c/file": delta], source: .live, now: start + Double(i))
        }
        let now = start + 3510
        let report = activity.report(directory: "/r/a", interval: 3600, now: now)
        let chart = try XCTUnwrap(report.trend)
        let narrow = chart.sampled(width: 220)
        XCTAssertLessThan(narrow.points.count, chart.points.count)
        XCTAssertEqual(narrow.points.map(\.netBytes).max(), 9999)
        XCTAssertEqual(narrow.points.last?.netBytes, report.net)
        XCTAssertEqual(narrow.points.reduce(0) { $0 + $1.deltaBytes }, report.net)
        activity.record(["/r/a/f": 50], source: .live, now: now)
        XCTAssertEqual(activity.report(directory: "/r/a", interval: 3600, now: now).trend?.points.last?.netBytes, 50)
        XCTAssertEqual(activity.report(directory: "/r/a", interval: 60, now: now).net, 50)
    }

    func testLegacyHourDoesNotLeakIntoRollingMinuteTotals() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let activity = SpaceActivity(root: "/r", now: start)
        activity.record(["/r/f": 200], source: .live, now: start + 10)
        activity.record(["/r/f": 30], source: .live, now: start + 2400)
        let end = start + 5400
        var old = activity.archive(scope: [], eventID: 1, records: 1, allocated: 230, now: end)
        for hour in old.hours.keys { old.hours[hour]?.detail = nil }
        let restored = SpaceActivity(root: "/r", now: end)
        restored.restore(old, scope: [], eventID: 1, records: 1, allocated: 230)
        let report = restored.report(directory: "/r", interval: 3600, now: end)
        XCTAssertEqual(report.net, 30)
        XCTAssertEqual(report.trend?.points.map(\.netBytes), [30])
    }
}

extension ActivityTests {
    func testShortRangesCountWholeMinutesFromTheirStart() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let activity = SpaceActivity(root: "/r", now: start)
        for minute in 0..<45 {
            activity.record(["/r/d/f": 1 << 12], source: .live, now: start + Double(minute * 60 + 20))
        }
        let now = start + 44 * 60 + 40
        for (span, minutes) in [(300, 6), (900, 16), (1_800, 31)] {
            let report = activity.report(directory: "/r/d", interval: TimeInterval(span), now: now)
            XCTAssertEqual(report.from, start + Double((44 - span / 60) * 60))
            XCTAssertEqual(report.net, Int64(minutes) << 12)
            XCTAssertEqual(report.trend?.points.last?.netBytes, report.net)
            XCTAssertEqual(activity.directoryWindow(directory: "/r/d", interval: TimeInterval(span), now: now).net, report.net)
            XCTAssertTrue(report.complete)
        }
        XCTAssertFalse(activity.report(directory: "/r/d", interval: 3600, now: now).complete)
    }

    /// Busy hours thin their samples to ten seconds or more, so a sample can
    /// hold changes from both sides of the start of a window.
    func testShortRangeTrendEndsAtItsNetChangeInABusyHour() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let activity = SpaceActivity(root: "/r", now: start)
        var checks = 0
        for second in 0..<5_400 {
            for write in 0..<5 {
                let id = second * 5 + write
                activity.record(["/r/\(id % 60)/f": Int64((id * 7919) % 4001 - 1500) << 12], source: .live,
                                now: start + Double(second))
            }
            guard second > 2_000, second % 397 == 0 else { continue }
            for interval in [300.0, 900, 1_800, 3_600] {
                for directory in ["/r", "/r/7"] {
                    let report = activity.report(directory: directory, interval: interval, now: start + Double(second))
                    XCTAssertEqual(report.trend?.points.last?.netBytes ?? 0, report.net, "\(directory) \(interval) at \(second)")
                    checks += 1
                }
            }
        }
        XCTAssertGreaterThan(checks, 60)
    }

    /// Nothing that lives as long as the monitor may grow with the paths it sees.
    func testStoppedHistoryKeepsOnlyTheRootTotalSinceStart() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let activity = SpaceActivity(root: "/r", now: start)
        for i in 0..<200 {
            activity.record(["/r/\(i)/f": 4096], source: .live, now: start + Double(i * 60))
        }
        let end = start + 3 * 3600
        let saved = activity.archive(scope: [], eventID: 1, records: 1, allocated: 5, now: end, stopped: true)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        var stopped = try XCTUnwrap(json["stopped"] as? [String: Any])
        var session = try XCTUnwrap(stopped["session"] as? [String: Any])
        XCTAssertEqual(session["paths"] as? [String: Int], ["/r": 200 * 4096])
        func restored(_ data: Data) throws -> ActivityReport {
            let copy = SpaceActivity(root: "/r", now: end)
            copy.restore(try JSONDecoder().decode(ActivityArchive.self, from: data),
                         scope: [], eventID: 1, records: 1, allocated: 5, stopped: true)
            return copy.report(directory: "/r", interval: 60, now: end)
        }
        XCTAssertEqual(try restored(JSONEncoder().encode(saved)).rootSession, 200 * 4096)
        // Earlier versions saved every path and the minute they started in.
        session["paths"] = ["/r": 7, "/r/a": 7, "/r/a/f": 7]
        session["owners"] = ["/r", "/r/a"]
        stopped["session"] = session
        stopped["startMinute"] = session
        json["stopped"] = stopped
        XCTAssertEqual(try restored(JSONSerialization.data(withJSONObject: json)).rootSession, 7)
        activity.clear(now: end)
        XCTAssertEqual(activity.report(directory: "/r", interval: 60, now: end).rootSession, 0)
    }
}

extension ActivityTests {
    /// Dropping only the files added since the last compaction must leave
    /// exactly what a compaction of the whole table leaves.
    func testCompactingAddedFilesMatchesCompactingTheWholeTable() throws {
        DispatchQueue.concurrentPerform(iterations: 40) { seed in
            var state = UInt64(seed + 1) &* 0x9E37_79B9_7F4A_7C15
            func next(_ bound: Int) -> Int {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return Int(state >> 33) % bound
            }
            func path() -> String { "/r" + (0..<(1 + next(5))).map { _ in "/\(next(9))" }.joined() }
            var fast = ActivityBucket(), whole = ActivityBucket()
            var dropped = 0
            for step in 0..<220 {
                var changes: [String: Int64] = [:], shared: [String: Int64] = [:]
                for _ in 0..<(1 + next(12)) {
                    let from = path(), bytes = Int64(next(2_000) - 900)
                    changes[from] = bytes
                    if next(3) == 0 { changes[path()] = -bytes }
                    // A move inside one directory leaves only a shared amount there.
                    if next(3) == 0 {
                        let moved = path()
                        changes[moved + "/from"] = bytes
                        changes[moved + "/to"] = -bytes
                        shared[moved + "/to"] = bytes
                    }
                    if next(4) == 0 { shared[from] = bytes }
                }
                let owners = next(6) == 0 ? [path()] : Set<String>()
                let posting = ActivityPosting(changes, root: "/r", owners: owners, possiblyShared: shared)
                let source: ActivitySource = next(3) == 0 ? .calibration : .live
                // Merging nothing makes the next compaction visit everything.
                whole.merge(ActivityBucket())
                fast.post(posting, source: source, limited: false)
                whole.post(posting, source: source, limited: false)
                if next(20) == 0 {
                    var slice = ActivityBucket()
                    slice.post(ActivityPosting([path(): 7], root: "/r", owners: []), source: .live, limited: false)
                    fast.merge(slice)
                    whole.merge(slice)
                }
                if step == 150 { fast.compact(root: "/r", limit: 8); whole.compact(root: "/r", limit: 8) }
                let before = fast.paths.count
                fast.compact(root: "/r", limit: 24)
                whole.compact(root: "/r", limit: 24)
                if fast.paths.count < before { dropped += 1 }
                guard fast.paths == whole.paths, fast.owners == whole.owners, fast.folded == whole.folded,
                      fast.sources == whole.sources, fast.limited == whole.limited else {
                    return XCTFail("Contents differ for seed \(seed) at step \(step)")
                }
                var parents = Set(["/", "/r"])
                for path in fast.paths.keys {
                    var parent = PathRules.parentOfNormalizedPath(path)
                    while let item = parent, parents.insert(item).inserted { parent = PathRules.parentOfNormalizedPath(item) }
                }
                for parent in parents.union(fast.folded) where fast.children(of: parent).sorted() != whole.children(of: parent).sorted() {
                    return XCTFail("Children of \(parent) differ for seed \(seed) at step \(step)")
                }
            }
            XCTAssertGreaterThan(dropped, 5, "seed \(seed)")
        }
    }

    func testCompactionForgetsSharedAmountsThatHadNoTotalOfTheirOwn() {
        var bucket = ActivityBucket()
        func post(_ changes: [String: Int64], shared: [String: Int64] = [:]) {
            bucket.post(ActivityPosting(changes, root: "/r", owners: [], possiblyShared: shared), source: .live, limited: false)
        }
        // The first compaction finds nothing to drop, so it has to note /r/moved.
        post(["/r/moved/a": 5, "/r/moved/b": -5], shared: ["/r/moved/b": 5])
        bucket = ActivityBucket(paths: [:], owners: [], folded: [], sources: bucket.sources.mapValues { $0.filter { $0.key == "/r/moved" } })
        for id in 0..<20 { bucket.post(ActivityPosting(["/r/\(id)/x": 1], root: "/r", owners: []), source: .live, limited: false) }
        for id in 0..<20 { bucket.post(ActivityPosting(["/r/\(id)/x": -1], root: "/r", owners: ["/r/\(id)/x"]), source: .live, limited: false) }
        bucket.compact(root: "/r", limit: 8)
        XCTAssertFalse(bucket.limited)
        XCTAssertEqual(bucket.sources[ActivityBucket.sharedAllocationKey], ["/r/moved": 5])
        for id in 0..<20 { post(["/r/\(id)/y": 1]) }
        bucket.compact(root: "/r", limit: 8)
        XCTAssertTrue(bucket.limited)
        XCTAssertEqual(bucket.sources[ActivityBucket.sharedAllocationKey], [:])
    }

    func testCompactionForgetsSharedAmountsMergedWithoutATotal() {
        var bucket = ActivityBucket()
        for id in 0..<20 { bucket.post(ActivityPosting(["/r/\(id)/x": 1], root: "/r", owners: []), source: .live, limited: false) }
        bucket.compact(root: "/r", limit: 8)
        let shared = [ActivityBucket.sharedAllocationKey: ["/r/moved": Int64(5)]]
        bucket.merge(ActivityBucket(paths: [:], owners: [], folded: [], sources: shared))
        for id in 0..<20 { bucket.post(ActivityPosting(["/r/later-\(id)/y": 1], root: "/r", owners: []), source: .live, limited: false) }
        bucket.compact(root: "/r", limit: 8)
        XCTAssertEqual(bucket.sources[ActivityBucket.sharedAllocationKey], [:])
    }
}

extension ActivityTests {
    func testDirectoryOnlyCompactionAfterDecodePreservesImplicitAncestorsAndSources() throws {
        let root = "/r"
        var paths = [root: Int64(300)]
        var directories: Set<String> = [root]
        for i in 0..<300 {
            let path = "/r/implicit/group/dir\(i)"
            paths[path] = 1
            directories.insert(path)
        }
        paths["/r/discard/leaf"] = 10
        paths["/r/implicit/group/leaf"] = -10
        let source = ActivityBucket.duplicateAllocationKey
        let original = ActivityBucket(paths: paths, owners: directories, folded: ["/r/old"],
                                      sources: [source: ["/r/missing": 7, "/r/discard/leaf": 2, "/r/implicit/group/dir0": 1]])
        var bucket = try ActivitySegment(bucket: original).tree().expand()
        let reader = bucket
        bucket.compact(root: root, limit: 128)
        XCTAssertEqual(reader.paths, paths)
        XCTAssertEqual(bucket.paths, paths.filter { directories.contains($0.key) })
        XCTAssertEqual(bucket.folded, ["/r/old", "/r/discard", "/r/implicit/group"])
        XCTAssertEqual(bucket.sources[source], ["/r/implicit/group/dir0": 1])
        XCTAssertTrue(bucket.limited)
        XCTAssertEqual(Set(bucket.children(of: root)), ["/r/implicit"])
        XCTAssertEqual(Set(bucket.children(of: "/r/implicit/group")), directories.subtracting([root]))
        bucket.compact(root: root, limit: 64)
        let reopened = try ActivitySegment(bucket: bucket).tree().expand()
        XCTAssertEqual(reopened.paths, bucket.paths)
        XCTAssertEqual(reopened.folded, bucket.folded)
        XCTAssertEqual(reopened.sources, bucket.sources)
    }
}

extension ActivityTests {
    func testGroupedAncestorsKeepCancelledAndNestedDirectoryBalances() {
        var changes = ["/r/a": Int64(42), "/r": -9, "/elsewhere": 100]
        for i in 0..<300 {
            changes["/r/a/b/f\(i)"] = i.isMultiple(of: 2) ? 10 : -10
            changes["/r/a/c/f\(i)"] = 2
        }
        let posting = ActivityPosting(changes, root: "/r", owners: ["/r/a"])
        XCTAssertEqual(posting.totals["/r/a/b"], 0)
        XCTAssertEqual(posting.totals["/r/a/c"], 600)
        XCTAssertEqual(posting.totals["/r/a"], 642)
        XCTAssertEqual(posting.totals["/r"], 633)
        XCTAssertEqual(posting.directories, ["/r", "/r/a", "/r/a/b", "/r/a/c"])
        XCTAssertNil(posting.totals["/elsewhere"])
    }

    func testLargeCalibrationMatchesIndependentBucketsAcrossTimeBoundaries() throws {
        try verifyLargePostings(source: .calibration)
    }

    func testLargeLiveBurstsMatchIndependentBucketsAcrossTimeBoundaries() throws {
        try verifyLargePostings(source: .live)
    }

    private func verifyLargePostings(source largeSource: ActivitySource) throws {
        let start = Date(timeIntervalSince1970: 360000)
        let history = SpaceActivity(root: "/r", now: start)
        var hours = [Int: ActivityBucket](), minutes = hours, seconds = hours
        func verify(_ actual: ActivityBucket?, _ expected: ActivityBucket?, hour: Bool) throws {
            let a = try XCTUnwrap(actual).expanded(), b = try XCTUnwrap(expected)
            XCTAssertEqual(a.paths, b.paths)
            XCTAssertEqual(a.owners, b.owners)
            XCTAssertEqual(a.folded, b.folded)
            XCTAssertEqual(a.sources, b.sources)
            XCTAssertEqual(a.limited, b.limited)
            XCTAssertEqual(a.byPath.paths, b.byPath.paths)
            if hour {
                XCTAssertEqual(a.samples("/r", byPath: false)?.map(\.offset), b.samples("/r", byPath: false)?.map(\.offset))
            } else { XCTAssertNil(a.detail) }
        }
        for (i, offset) in [1, 1, 2, 3, 61, 61, 3601].enumerated() {
            let date = start + Double(offset)
            let time = Int(date.timeIntervalSince1970), minute = time / 60, hour = time / 3600
            let source: ActivitySource = i == 2 ? .live : largeSource
            var changes = [String: Int64](), duplicates = changes
            for j in 0..<(i == 2 ? 1 : 2300) {
                let key = "/r/d\(i)/f\(j)"
                changes[key] = j.isMultiple(of: 3) ? -4096 : 8192
                if (largeSource == .calibration || i >= 3) && j.isMultiple(of: 5) { duplicates[key] = changes[key] }
            }
            let posting = ActivityPosting(changes, root: "/r", owners: [], possiblyShared: duplicates, duplicate: duplicates)
            history.record(changes, source: source, now: date, possiblyShared: duplicates, duplicate: duplicates)
            hours[hour, default: .init()].post(posting, source: source, limited: false, offset: offset % 3600)
            minutes[minute, default: .init()].post(posting, source: source, limited: false)
            seconds[time, default: .init()].post(posting, source: source, limited: false)
            hours[hour]?.compact(root: "/r", limit: 1024)
            minutes[minute]?.compact(root: "/r", limit: 1024)
            seconds[time]?.compact(root: "/r", limit: 1024)
            let read = history.timelineRead(now: date)
            try verify(read.hours[hour], hours[hour], hour: true)
            try verify(read.minutes[minute], minutes[minute], hour: false)
            try verify(read.seconds[time], seconds[time], hour: false)
        }
    }
}

extension ActivityTests {
    func testWideCalibrationPreselectionMatchesFullRankingAndRejectsOverlap() throws {
        let root = "/r"
        for parent in [root, "/r/a/b"] {
            let changes = Dictionary(uniqueKeysWithValues: (0..<3200).map { i in
                (parent + "/f\(i)", Int64(i.isMultiple(of: 5) ? -100_000_000 : 8192))
            })
            let posting = ActivityPosting(changes, root: root, owners: [])
            var existing = ActivityBucket()
            existing.post(ActivityPosting(["/r/other": 1000, "/r/d/old": 800_000_000],
                                          root: root, owners: []), source: .live, limited: false)
            let reduced = try XCTUnwrap(ActivityBucket.rankedSiblings(posting, root: root, limit: 1024,
                                                                     buckets: [existing, nil, nil]))
            var full = existing, fast = existing
            full.post(posting, source: .calibration, limited: false, offset: 25)
            fast.post(reduced, source: .calibration, limited: false, offset: 25)
            full.compact(root: root, limit: 1024)
            fast.compact(root: root, limit: 1024, preselected: true)
            XCTAssertEqual(fast.paths, full.paths)
            XCTAssertEqual(fast.folded, full.folded)
            XCTAssertEqual(fast.owners, full.owners)
            XCTAssertEqual(fast.sources, full.sources)
            XCTAssertEqual(fast.limited, full.limited)
            XCTAssertEqual(fast.samples(root, byPath: false)?.map(\.level), full.samples(root, byPath: false)?.map(\.level))
            XCTAssertNil(ActivityBucket.rankedSiblings(posting, root: root, limit: 1024, buckets: [fast]))
            existing.add(parent + "/f1", bytes: 1, source: .live)
            XCTAssertNil(ActivityBucket.rankedSiblings(posting, root: root, limit: 1024, buckets: [existing]))
        }
    }
}
