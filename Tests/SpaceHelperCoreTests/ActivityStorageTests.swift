import Foundation
import XCTest
@testable import SpaceHelperCore

final class ActivityStorageTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func fixture(_ test: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try test(directory.appendingPathComponent("test.activity.json"))
    }

    private func restore(_ archive: ActivityArchive) -> SpaceActivity {
        let h = SpaceActivity(root: archive.root, now: archive.saved)
        h.restore(archive, scope: archive.scope, fileSystemVolumeUUID: archive.fileSystemVolumeUUID,
                  eventID: archive.eventID, records: archive.records, allocated: archive.allocated, stopped: true)
        return h
    }

    private func verify(_ a: ActivityArchive, _ b: ActivityArchive, paths: [String]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        func compare(_ old: [Int: ActivityBucket], _ new: [Int: ActivityBucket]) throws {
            XCTAssertEqual(Set(old.keys), Set(new.keys))
            for (key, raw) in old {
                let left = raw.expanded()
                let right = try XCTUnwrap(new[key]).expanded()
                XCTAssertTrue(left.paths == right.paths, "delta mismatch in bucket \(key)")
                XCTAssertTrue(left.sources == right.sources, "source mismatch in bucket \(key)")
                XCTAssertTrue(left.owners == right.owners, "owners mismatch in bucket \(key)")
                XCTAssertTrue(left.folded == right.folded, "folded mismatch in bucket \(key)")
                XCTAssertEqual(left.limited, right.limited)
                XCTAssertEqual(try encoder.encode(left.detail), try encoder.encode(right.detail))
            }
        }
        try compare(a.hours, b.hours)
        try compare(a.minutes, b.minutes)
        XCTAssertEqual(a.saved, b.saved)
        XCTAssertEqual(a.eventID, b.eventID)
        XCTAssertEqual(a.unavailable, b.unavailable)
        XCTAssertEqual(try encoder.encode(a.anchors), try encoder.encode(b.anchors))
        XCTAssertEqual(a.pendingOverlap, b.pendingOverlap)
        let before = a.boundaries?.closed ?? [:], after = b.boundaries?.closed ?? [:]
        XCTAssertEqual(Set(before.keys), Set(after.keys))
        for (hour, slices) in before { try compare(slices, after[hour] ?? [:]) }
        let old = restore(a), new = restore(b)
        for path in paths {
            for hours in [1.0, 6, 12, 24] {
                let options = AnalysisOptions()
                let left = try old.analysis(directory: path, interval: hours * 3600, now: a.saved,
                                            minimum: 1, options: options)
                let right = try new.analysis(directory: path, interval: hours * 3600, now: b.saved,
                                             minimum: 1, options: options)
                XCTAssertTrue(left == right, "rapid changes differ after compression at \(hours)h")
            }
            let first = old.chartHistory(directory: path, now: a.saved)
            let second = new.chartHistory(directory: path, now: b.saved)
            XCTAssertTrue(first.points == second.points, "pan series changed")
            XCTAssertEqual(first.gaps, second.gaps)
            for span: Double? in [nil, 60, 3600, 21600, 43200, 86400] {
                let x = old.report(directory: path, interval: span, now: a.saved)
                let y = new.report(directory: path, interval: span, now: b.saved)
                XCTAssertEqual(x.net, y.net)
                XCTAssertTrue(x.children == y.children, "children changed")
                XCTAssertEqual(x.sources, y.sources)
                XCTAssertEqual(x.correction, y.correction)
                XCTAssertEqual(x.rootRate, y.rootRate)
                XCTAssertEqual(x.directoryRate, y.directoryRate)
                XCTAssertEqual(x.from, y.from)
                XCTAssertEqual(x.limited, y.limited)
                XCTAssertEqual(x.complete, y.complete)
                XCTAssertEqual(x.gap, y.gap)
                XCTAssertEqual(x.incompleteCoverage, y.incompleteCoverage)
                XCTAssertTrue(x.trend == y.trend, "live series changed")
            }
        }
    }

    func testSharedAllocationSurvivesCompactHistoryWithoutChangingRates() throws {
        try fixture { url in
            let activity = SpaceActivity(root: "/r", now: start)
            let directory = "/r/clone", file = directory + "/payload"
            activity.record([file: -4096, "/r/other": 1024], source: .live,
                            now: start + 2, possiblyShared: [file: -4096])
            activity.record(["/r/private": 512], source: .restricted, now: start + 3)
            let short = activity.report(directory: "/r", interval: 60, now: start + 6)
            XCTAssertEqual(short.net, -2560)
            XCTAssertEqual(short.possiblySharedAllocationDelta, -4096)
            XCTAssertEqual(short.correction, 0)
            XCTAssertEqual(short.rootRate, -2560.0 / 6)
            let end = start + 3610
            activity.record(["/r/live": 1], source: .live, now: end - 1)
            let archive = activity.archive(scope: ["disk"], eventID: 2, records: 2, allocated: 1, now: end)
            try ChangeHistoryStore.Writer().save(archive, to: url, periodic: false)
            let saved = try XCTUnwrap(ChangeHistoryStore.load(from: url)?.activity)
            let reopened = restore(saved)
            let report = reopened.report(directory: directory, interval: 6 * 3600, now: end)
            XCTAssertEqual(report.net, -4096)
            XCTAssertEqual(report.possiblySharedAllocationDelta, -4096)
            XCTAssertEqual(report.correction, 0)
            let rolling = reopened.report(directory: directory, interval: 3608, now: end)
            XCTAssertEqual(rolling.net, -4096)
            XCTAssertEqual(rolling.possiblySharedAllocationDelta, -4096)
        }
    }

    func testLegacyMigrationAndColdQueries() throws {
        try fixture { url in
            let live = SpaceActivity(root: "/r", now: start)
            live.markIndexFreeze(savedAt: start, eventID: 1, records: 2, allocated: 0)
            let sources: [ActivitySource] = [.live,.replay,.coverage,.restricted,.calibration,.recovery,.allocationProbe]
            for i in 0..<1500 {
                let n = Int64(i % 29 - 14) * 4096
                live.record(["/r/資料/é/f": n, "/r/b/f": -n, "/r/c/f": 1], source: sources[i%7],
                            now: start + Double(60*i + 2))
            }
            live.setIssues(["/r/no-access"], now: start + 89997)
            let end = start + 89998
            let old = live.archive(scope: ["disk"], eventID: 2, records: 5, allocated: 1500, now: end, stopped: true)
            let legacy = try JSONEncoder().encode(StoredChangeHistory(activity: old))
            try legacy.write(to: url)
            let read = try XCTUnwrap(ChangeHistoryStore.load(from: url)?.activity)
            XCTAssertEqual(try Data(contentsOf: url), legacy)
            try ChangeHistoryStore.Writer().save(read, to: url, periodic: false)
            let packed = try XCTUnwrap(ChangeHistoryStore.load(from: url)?.activity)
            try verify(old, packed, paths: ["/r", "/r/資料/e\u{301}", "/r/b", "/r/missing"])
            let new = restore(packed)
            new.record(["/r/c/f": 19], source: .live, now: end)
            XCTAssertEqual(new.report(directory: "/r/c", interval: nil, now: end).net, 1519)
            XCTAssertEqual(restore(packed).report(directory: "/r/c", interval: nil, now: end).net, 1500)
        }
    }

    func testBinaryExtremesAndImplicitPaths() throws {
        let original = ActivityBucket(paths: ["/r/a/b/x": .max, "/r/a/b/y": .min, "/r/z": 0, "/\u{301}leading": 2],
                                      owners: ["/r/z"], folded: ["/r/absent"],
                                      sources: ["future": ["/r/z": 0, "/r/a/b/x": .min], "empty": [:]])
        let segment = try ActivitySegment(bucket: original)
        let copy = segment.tree().expand()
        XCTAssertEqual(original.paths, copy.paths)
        XCTAssertEqual(original.sources, copy.sources)
        XCTAssertEqual(original.folded, copy.folded)
        XCTAssertEqual(segment.reading("/r").children.map(\.path), ["/r/a", "/r/z"])
        XCTAssertNil(segment.amount("/r/a"))
        XCTAssertTrue(segment.reading("/r/absent").folded)
        XCTAssertThrowsError(try ActivitySegment(validating: Data(repeating: .max, count: 16), expected: nil))
        XCTAssertThrowsError(try ActivitySegment(validating: segment.bytes, expected: String(repeating: "0", count: 64)))
    }

    func testLegacyPackingFailurePreservesOriginal() throws {
        try fixture { url in
            let live = SpaceActivity(root: "/r", now: start)
            var a = live.archive(scope: [], eventID: 1, records: 1, allocated: 1, now: start)
            a.hours[a.hour] = ActivityBucket(paths: ["relative": 9], owners: [], folded: [], sources: [:])
            let original = try JSONEncoder().encode(StoredChangeHistory(activity: a))
            try original.write(to: url)
            let loaded = try XCTUnwrap(ChangeHistoryStore.load(from: url)?.activity)
            XCTAssertEqual(loaded.hours[a.hour]?.amount("relative"), 9)
            XCTAssertThrowsError(try ChangeHistoryStore.Writer().save(loaded, to: url, periodic: false))
            XCTAssertEqual(try Data(contentsOf: url), original)
        }
    }

    func testClosedCorrectionAndReplacementForceNewBase() throws {
        try fixture { url in
            let live = SpaceActivity(root: "/r", now: start + 3601)
            let writer = ChangeHistoryStore.Writer()
            func checkpoint(_ t: Double) throws {
                let a = live.archive(scope: [], eventID: 1, records: 1, allocated: 1, now: start + t)
                try writer.save(a, to: url, periodic: true)
                let loaded = try XCTUnwrap(ChangeHistoryStore.load(from: url)?.activity)
                try verify(a, loaded, paths: ["/r", "/r/old"])
            }
            live.importLegacy(path: "/r/old", delta: 10, date: start)
            try checkpoint(3602)
            live.importLegacy(path: "/r/old", delta: -9, date: start)
            try checkpoint(3603)
            try ChangeHistoryStore.saveSync(StoredChangeHistory(), to: url)
            try checkpoint(3604)
            let part = try XCTUnwrap(FileManager.default.contentsOfDirectory(
                at: ChangeHistoryStore.segmentURL(for: url), includingPropertiesForKeys: nil).first)
            try Data([0]).write(to: part)
            XCTAssertNil(ChangeHistoryStore.load(from: url))
        }
    }

    func testUnreadableHistoryPreservesOriginalAndWritesASeparateContinuation() throws {
        try fixture { url in
            let live = SpaceActivity(root: "/r", now: start)
            live.record(["/r/old": 100], source: .live, now: start + 1)
            live.record(["/r/other": -50], source: .live, now: start + 3601)
            try ChangeHistoryStore.Writer().save(
                live.archive(scope: [], eventID: 1, records: 1, allocated: 50, now: start + 3602),
                to: url, periodic: false)
            let manifest = try Data(contentsOf: url)
            let originalParts = try FileManager.default.contentsOfDirectory(
                at: ChangeHistoryStore.segmentURL(for: url), includingPropertiesForKeys: nil)
            XCTAssertGreaterThan(originalParts.count, 1)
            try Data([0]).write(to: try XCTUnwrap(originalParts.first))
            let remaining = try originalParts.map { try Data(contentsOf: $0) }

            let recovery = ChangeHistoryStore.Writer()
            let opened = recovery.prepare(url)
            XCTAssertNil(opened.history)
            XCTAssertEqual(opened.issue, .damaged)
            let continuation = SpaceActivity(root: "/r", now: start + 3700)
            continuation.record(["/r/new": 70], source: .live, now: start + 3701)
            try recovery.save(continuation.archive(scope: [], eventID: 2, records: 2, allocated: 120, now: start + 3702),
                              to: url, periodic: true)
            XCTAssertEqual(try Data(contentsOf: url), manifest)
            XCTAssertEqual(try originalParts.map { try Data(contentsOf: $0) }, remaining)
            let reloaded = try XCTUnwrap(ChangeHistoryStore.Writer().prepare(url).history?.activity)
            XCTAssertEqual(reloaded.hours[reloaded.hour]?.amount("/r/new"), 70)
            XCTAssertTrue(FileManager.default.fileExists(atPath: ChangeHistoryStore.recoveryURL(for: url)
                .appendingPathComponent("1.activity.json").path))
        }
    }

    func testSegmentDirectoryCannotRedirectWrites() throws {
        try fixture { url in
            let dir = ChangeHistoryStore.segmentURL(for: url)
            let folder = url.deletingLastPathComponent()
            try FileManager.default.createSymbolicLink(at: dir, withDestinationURL: folder)
            let live = SpaceActivity(root: "/r", now: start)
            live.record(["/r/a": 2], source: .live, now: start)
            let a = live.archive(scope: [], eventID: 1, records: 1, allocated: 1, now: start)
            XCTAssertThrowsError(try ChangeHistoryStore.Writer().save(a, to: url, periodic: false))
            ChangeHistoryStore.delete(at: url)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [dir.lastPathComponent])
        }
    }

    func testIncrementalReuseDamageAndDeletion() throws {
        try fixture { url in
            let writer = ChangeHistoryStore.Writer(), h = SpaceActivity(root: "/r", now: start)
            func save(_ seconds: Double) throws {
                try writer.save(h.archive(scope: [], eventID: 5, records: 2, allocated: 0, now: start + seconds),
                                to: url, periodic: true)
            }
            h.record(["/r/old/file": 10], source: .live, now: start)
            try save(3601)
            let base = try Data(contentsOf: url)
            let dir = ChangeHistoryStore.segmentURL(for: url)
            func files() throws -> Set<URL> {
                Set(try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil))
            }
            let initial = try files()
            let times = try initial.map { try $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
            h.record(["/r/now/file": 30], source: .recovery, now: start + 3602)
            try save(3603)
            XCTAssertEqual(try Data(contentsOf: url), base)
            XCTAssertEqual(try initial.map { try $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }, times)
            let loaded = try XCTUnwrap(ChangeHistoryStore.load(from: url)?.activity)
            XCTAssertEqual(restore(loaded).report(directory: "/r", interval: 86400, now: loaded.saved).net, 40)
            let export = url.appendingPathExtension("export")
            try ChangeHistoryStore.exportJSON(from: url, to: export)
            XCTAssertThrowsError(try ChangeHistoryStore.exportJSON(from: url, to: url))
            let standalone = try JSONDecoder().decode(StoredChangeHistory.self, from: Data(contentsOf: export))
            XCTAssertEqual(standalone.version, 1)
            try verify(loaded, XCTUnwrap(standalone.activity), paths: ["/r", "/r/now"])
            for part in try files().subtracting(initial) { try Data("broken".utf8).write(to: part) }
            XCTAssertEqual(ChangeHistoryStore.load(from: url)?.activity?.saved, start + 3601)
            try save(3604)
            XCTAssertEqual(ChangeHistoryStore.load(from: url)?.activity?.saved, start + 3604)
            try save(7201)
            XCTAssertFalse(FileManager.default.fileExists(atPath: ChangeHistoryStore.recentURL(for: url).path))
            let foreign = dir.appendingPathComponent("unrelated")
            try Data([1]).write(to: foreign)
            ChangeHistoryStore.delete(at: url)
            XCTAssertEqual(try files().map(\.lastPathComponent), [foreign.lastPathComponent])
            XCTAssertEqual(restore(loaded).report(directory: "/r", interval: 86400, now: loaded.saved).net, 40)
        }
    }
}

extension ActivityStorageTests {
    func testWideWindowAndSourceIdentityAfterEviction() throws {
        try fixture { url in
            let live = SpaceActivity(root: "/r", now: start)
            let paths = ["/r", "/r/a", "/r/a/up", "/r/a/down", "/r/a/up/f", "/r/a/down/f"]
            let store = IndexStore(rootPath: "/r", records: paths.enumerated().map { i, path in
                FileMetadata(path: path, identity: FileIdentity(deviceID: 1, fileID: UInt64(i+1)),
                             physicalDeviceID: 1, kind: i < 4 ? .directory : .file,
                             logicalSize: 0, allocatedSize: 0, dataAllocatedSize: 0, linkCount: 1, cloneID: nil,
                             cloneReferenceCount: 1, flags: 0, extendedFlags: 0, modificationSeconds: 0, modificationNanoseconds: 0)
            })
            let writer = ChangeHistoryStore.Writer()
            let end = start + 21600 + 600
            var changes = ["/r/a/up/f": Int64(500), "/r/a/down/f": -500]
            for i in 0..<2200 { changes["/r/noise/d\(i)/file"] = Int64(i+1) }
            live.record(changes, source: .recovery, now: start + 1200)
            live.record(["/r/a/up/f": -10], source: .live, now: start + 3601)
            let original = live.archive(scope: [], eventID: 3, records: 4, allocated: 5, now: end)
            try writer.save(original, to: url, periodic: true)
            let copy = try XCTUnwrap(ChangeHistoryStore.load(from: url)?.activity)
            let restored = restore(copy)
            let rows = live.directoryWindow(directory: "/r/a", interval: 21600, now: end).locate(in: store, minimum: 1)
            XCTAssertFalse(rows.isEmpty)
            XCTAssertEqual(rows, restored.directoryWindow(directory: "/r/a", interval: 21600, now: end).locate(in: store, minimum: 1))
            live.record(["/r/a/up/f": 29], source: .calibration, now: end + 1)
            let next = live.archive(scope: [], eventID: 4, records: 4, allocated: 34, now: end + 2)
            try writer.save(next, to: url, periodic: true)
            XCTAssertEqual(restore(copy).report(directory: "/r/a", interval: 21600, now: end).net, -10)
            let update = try XCTUnwrap(ChangeHistoryStore.load(from: url)?.activity)
            XCTAssertEqual(restore(update).report(directory: "/r/a", interval: 21600, now: end + 2).net, 19)
            XCTAssertLessThanOrEqual(ActivitySegment.cache.usage, ActivitySegment.cache.budget)
        }
    }

    // Optional local qualification. Only read an explicitly supplied pair
    // of offline fixtures. Never resolve a user's Application Support path.
    func testOfflineHistoryPair() throws {
        guard let root = ProcessInfo.processInfo.environment["SPACE_HELPER_HISTORY_FIXTURES"] else { return }
        let dir = URL(fileURLWithPath: root)
        let url = dir.appendingPathComponent("input/history.activity.json")
        func legacy(_ url: URL) throws -> StoredChangeHistory {
            try JSONDecoder().decode(StoredChangeHistory.self, from: Data(contentsOf: url, options: .mappedIfSafe))
        }
        let base = try legacy(url)
        var original = try XCTUnwrap(base.activity)
        if let id = base.baseID, let recent = try? legacy(ChangeHistoryStore.recentURL(for: url)),
           recent.baseID == id, let merged = recent.activity?.addingClosedHours(from: original) { original = merged }
        let new = try XCTUnwrap(ChangeHistoryStore.load(from: dir.appendingPathComponent("compact/history.activity.json"))?.activity)
        let paths = [original.root, "/Users", "/private", "/private/var", "/System", "/Applications"]
        try verify(original, new, paths: paths)
        let slices = original.boundaries?.closed.values.reduce(0) { $0 + $1.count } ?? 0
        print("OFFLINE_HISTORY verified hours=\(original.hours.count) minutes=\(original.minutes.count) slices=\(slices)")
    }
}

extension ActivityStorageTests {
    // Exercise eviction, repeated periodic writes, and a fresh reload on a
    // full day of dense, mixed-sign traffic without a real filesystem scan.
    func testSyntheticDay() throws {
        guard ProcessInfo.processInfo.environment["SPACE_HELPER_HISTORY_DAY"] == "1" else {
            throw XCTSkip("Opt in with SPACE_HELPER_HISTORY_DAY=1")
        }
        try fixture { url in
            let writer = ChangeHistoryStore.Writer()
            let live = SpaceActivity(root: "/r", now: start)
            let paths = (0..<768).map { "/r/group-\($0 % 12)/library/cache/item-\($0)" }
            let owners = Set(paths)
            var expected = [Int64](), single = [Int64]()
            for minute in 0..<1470 {
                var changes = [String: Int64]()
                for (i, path) in paths.enumerated() {
                    changes[path] = Int64((minute * 37 + i * 317) % 1009 - 498) * 4096
                }
                expected.append(changes.values.reduce(0, +))
                single.append(changes[paths[0]]!)
                let time = start + Double(minute * 60 + 1)
                live.record(changes, source: minute % 3 == 0 ? .recovery : .live, now: time, owners: owners)
                if minute % 10 == 9 {
                    let a = live.archive(scope: [], eventID: 1, records: 1, allocated: 1, now: time)
                    try writer.save(a, to: url, periodic: true)
                }
            }
            let archive = try XCTUnwrap(ChangeHistoryStore.load(from: url)?.activity)
            let restored = restore(archive)
            let now = archive.saved
            for hours in [1, 6, 12, 24] {
                let span = Double(hours * 3600)
                for (path, series) in [("/r", expected), (paths[0], single)] {
                    let report = restored.report(directory: path, interval: span, now: now)
                    let reference = live.report(directory: path, interval: span, now: now)
                    XCTAssertEqual(report.net, reference.net)
                    XCTAssertEqual(report.net, series.suffix(hours * 60 + 1).reduce(0, +))
                    XCTAssertEqual(report.sources, reference.sources)
                    XCTAssertTrue(report.children == reference.children)
                }
            }
            let segments = ChangeHistoryStore.segmentURL(for: url)
            let files = try FileManager.default.contentsOfDirectory(at: segments, includingPropertiesForKeys: nil)
            let bytes = try (files + [url, ChangeHistoryStore.recentURL(for: url)]).reduce(0) {
                $0 + (try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            }
            XCTAssertLessThanOrEqual(ActivitySegment.cache.usage, ActivitySegment.cache.budget)
            print("SYNTHETIC_DAY bytes=\(bytes) segments=\(files.count) cache=\(ActivitySegment.cache.usage)")
        }
    }
}
