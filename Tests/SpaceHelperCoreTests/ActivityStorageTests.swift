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
            for span: TimeInterval in [60, 300, 1800, 604_800, 3600, 21600, 43200, 86400] {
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

    /// Compares with the history of the same changes under the other path.
    func testHistoryFollowsItsFolderToAnotherPath() throws {
        try fixture { url in
            func record(under root: String) -> ActivityArchive {
                let activity = SpaceActivity(root: root, now: start)
                activity.setRetention(days: 7)
                for step in 0..<400 {
                    let now = start + Double(step) * 97, file = root + "/a\(step % 5)/b\(step % 3)/cafe\u{301}\(step % 40)"
                    let source: ActivitySource = step % 11 == 0 ? .replay : step % 13 == 0 ? .calibration : .live
                    activity.record([file: Int64(step * 4096 - 500_000), root + "/top": 512], source: source, limited: step % 17 == 0,
                                    now: now, possiblyShared: step % 7 == 0 ? [file: 4096] : [:], duplicate: step % 9 == 0 ? [file: 2048] : [:])
                }
                return activity.archive(scope: ["journal", root + "/z", "/elsewhere"], fileSystemVolumeUUID: "volume", eventID: 9,
                                        records: 5, allocated: 7, now: start + 400 * 97)
            }
            let old = "/Volumes/big", new = "/Volumes/a/new name"
            let control = record(under: new)
            try ChangeHistoryStore.saveSync(StoredChangeHistory(activity: record(under: old)), to: url)
            let stored = try XCTUnwrap(ChangeHistoryStore.load(from: url)?.activity)
            XCTAssertTrue(stored.hours.values.contains { $0.cold != nil })
            let moved = stored.moved(to: new)
            XCTAssertEqual(moved.scope, ["journal", "/Volumes/a/new name/z", "/elsewhere"].prefix(1) + ["/Volumes/a/new name/z", "/elsewhere"].sorted())
            let paths = [new, new + "/a1", new + "/a1/b1", new + "/a1/b1/cafe\u{301}16", new + "/top"]
            try verify(moved, control, paths: paths)
            for (hour, bucket) in moved.hours {
                guard let cold = bucket.cold else { continue }
                XCTAssertEqual(cold.id, try ActivitySegment(bucket: bucket.expanded()).id)
                XCTAssertEqual(cold.id, try ActivitySegment(bucket: try XCTUnwrap(control.hours[hour])).id)
            }
            // Saved and moved back, nothing has changed.
            try ChangeHistoryStore.saveSync(StoredChangeHistory(activity: moved), to: url)
            let back = try XCTUnwrap(ChangeHistoryStore.load(from: url)?.activity).moved(to: old)
            try verify(back, stored, paths: [old, old + "/a1", old + "/a2/b2"])
            XCTAssertEqual(back.scope.first, "journal")
        }
    }

    func testPathMoveKeepsOtherPaths() {
        let accented = PathMove(from: "/Volumes/Caf\u{e9}", to: "/Volumes/B")
        XCTAssertEqual(accented("/Volumes/Cafe\u{301}/skip"), "/Volumes/B/skip")
        XCTAssertEqual(accented("/Volumes/Cafe\u{301}"), "/Volumes/B")
        XCTAssertEqual(accented("/Volumes/Cafe"), "/Volumes/Cafe")
        let move = PathMove(from: "/Volumes/big", to: "/Volumes/big 1")
        XCTAssertEqual(move("/Volumes/big"), "/Volumes/big 1")
        XCTAssertEqual(move("/Volumes/big/a"), "/Volumes/big 1/a")
        XCTAssertEqual(move("/Volumes/bigger/a"), "/Volumes/bigger/a")
        XCTAssertEqual(PathMove(from: "/", to: "/x")("/a"), "/x/a")
        XCTAssertEqual(PathMove(from: "/x", to: "/")("/x/a"), "/a")
        XCTAssertEqual(PathMove(from: "/x", to: "/")("/x"), "/")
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

    private func anchored(directories: Int) -> (SpaceActivity, UUID) {
        let live = SpaceActivity(root: "/", now: start)
        let base = UUID()
        live.record(["/closed/f": 1], source: .live, now: start - 7200)
        live.attachIndexCheckpoint(savedAt: start, checkpointID: base, baseID: base, eventID: 1, records: 9, allocated: 100)
        // Balanced changes must not make a reader without the details accept them.
        for index in 0..<directories {
            live.record(["/資料/long-directory-name-\(index)/f": index % 2 == 0 ? 4096 : -4096], source: .live, now: start + 1)
        }
        return (live, base)
    }

    func testLargeAnchorsArePackedAndStillMatchTheirCheckpoint() throws {
        try fixture { url in
            let (live, base) = anchored(directories: 4_000)
            let writer = ChangeHistoryStore.Writer()
            func save(_ seconds: Double) throws -> ActivityArchive {
                let archive = live.archive(scope: ["disk"], eventID: 2, records: 9, allocated: 100, now: start + seconds)
                try writer.save(archive, to: url, periodic: true)
                return archive
            }
            _ = try save(2)
            let recent = ChangeHistoryStore.recentURL(for: url)
            var saved = try save(3)
            XCTAssertTrue(FileManager.default.fileExists(atPath: recent.path))
            for file in [url, recent] {
                XCTAssertLessThan(try Data(contentsOf: file).count, 8_192)
            }
            func parts() throws -> Set<String> {
                Set(try FileManager.default.contentsOfDirectory(atPath: ChangeHistoryStore.segmentURL(for: url).path))
            }
            let before = try parts()
            for index in 0..<5 {
                live.record(["/more-\(index)/f": 8192, "/less-\(index)/f": -8192], source: .live, now: start + 4)
                saved = try save(Double(5 + index))
            }
            // Replaced details are removed and the ones the base refers to stay.
            XCTAssertLessThanOrEqual(try parts().count, before.count + 3)
            let loaded = try XCTUnwrap(ChangeHistoryStore.load(from: url)?.activity)
            XCTAssertEqual(loaded.anchors?.map(\.direct), saved.anchors?.map(\.direct))
            XCTAssertEqual(loaded.anchors?.first?.direct.count, 4_010)
            let next = SpaceActivity(root: "/", now: start + 20)
            XCTAssertEqual(next.restore(loaded, scope: ["disk"], eventID: 0, records: 9, allocated: 100,
                                        indexSavedAt: start, checkpointID: base), .anchored)
            next.record(["/more-1/f": 8192], source: .replay, now: start + 21)
            XCTAssertEqual(next.report(directory: "/more-1", interval: 3600, now: start + 22).net, 8192)
        }
    }

    func testPlaceholderWrittenBackByAnOlderVersionDoesNotBlockSaving() throws {
        try fixture { url in
            let (live, base) = anchored(directories: 100)
            var archive = live.archive(scope: ["disk"], eventID: 2, records: 9, allocated: 100, now: start + 2)
            archive.anchors![0].direct[""] = .min
            try ChangeHistoryStore.Writer().save(archive, to: url, periodic: false, requiredForIndex: true)
            let loaded = try XCTUnwrap(ChangeHistoryStore.load(from: url)?.activity)
            XCTAssertEqual(loaded.anchors?.first?.direct.count, 101)
            let next = SpaceActivity(root: "/", now: start + 3)
            XCTAssertEqual(next.restore(loaded, scope: ["disk"], eventID: 0, records: 9, allocated: 100,
                                        indexSavedAt: start, checkpointID: base), .unverified)
        }
    }

    func testOnlyLargeAnchorsUseSegments() throws {
        for (directories, packed) in [(ActivityAnchor.inlineLimit, false), (ActivityAnchor.inlineLimit + 1, true)] {
            try fixture { url in
                let (live, _) = anchored(directories: directories)
                let archive = live.archive(scope: ["disk"], eventID: 2, records: 9, allocated: 100, now: start + 2)
                try ChangeHistoryStore.Writer().save(archive, to: url, periodic: false)
                XCTAssertEqual(try String(contentsOf: url, encoding: .utf8).contains("-9223372036854775808"), packed)
                let export = url.appendingPathExtension("export")
                try ChangeHistoryStore.exportJSON(from: url, to: export)
                let copy = try JSONDecoder().decode(StoredChangeHistory.self, from: Data(contentsOf: export))
                XCTAssertEqual(copy.activity?.anchors?.first?.direct, archive.anchors?.first?.direct)
            }
        }
    }

    func testPackedAnchorsAreRejectedWithoutTheirSegment() throws {
        try fixture { url in
            let (live, base) = anchored(directories: 100)
            let archive = live.archive(scope: ["disk"], eventID: 2, records: 9, allocated: 100, now: start + 2)
            try ChangeHistoryStore.Writer().save(archive, to: url, periodic: false)
            // Read the manifest the way a version without anchor segments does.
            struct Manifest: Decodable {
                struct Activity: Decodable { let anchors: [Anchor] }
                struct Anchor: Decodable { let direct: [String: Int64]; let segment: String }
                let activity: Activity
            }
            let stored = try XCTUnwrap(JSONDecoder().decode(Manifest.self, from: Data(contentsOf: url)).activity.anchors.first)
            let older = ActivityAnchor(savedAt: start, eventID: 1, records: 9, allocated: 100,
                                       direct: stored.direct, checkpointID: base)
            for difference: Int64 in [-1, 0, 1] {
                var total = archive
                total.allocated += difference
                XCTAssertFalse(older.matches(savedAt: start, checkpointID: base, eventID: 1, records: 9,
                                             allocated: 100, archive: total))
            }
            XCTAssertTrue(try XCTUnwrap(archive.anchors?.first).matches(savedAt: start, checkpointID: base, eventID: 1,
                                                                        records: 9, allocated: 100, archive: archive))
            try FileManager.default.removeItem(at: ChangeHistoryStore.segmentURL(for: url)
                .appendingPathComponent("space-v2-\(stored.segment).shb"))
            XCTAssertNil(ChangeHistoryStore.load(from: url))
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
            XCTAssertEqual(new.report(directory: "/r/c", interval: 604_800, now: end).net, 1519)
            XCTAssertEqual(restore(packed).report(directory: "/r/c", interval: 604_800, now: end).net, 1500)
        }
    }

    func testPrivateBackingSurvivesTruncationEvictionAndUnlink() throws {
        try fixture { url in
            let fm = FileManager.default
            let scratch = url.deletingLastPathComponent().appendingPathComponent("private", isDirectory: true)
            try fm.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let bucket = wideBucket()
            let parts = HistoryParts(url)
            let original = try ActivitySegment(bucket: bucket)
            XCTAssertGreaterThan(original.byteCount, 65_536)
            let id = try parts.save(original)
            let file = parts.directory.appendingPathComponent("space-v2-\(id).shb")
            let probe = scratch.appendingPathComponent("probe")
            guard clonefile(file.path, probe.path, 0) == 0 else { throw XCTSkip("Requires volume cloning") }
            try fm.removeItem(at: probe)
            let held = try HistoryParts(url, temporaryDirectory: scratch).load(id)
            XCTAssertTrue(held.isFileBacked)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: scratch.path), [])
            XCTAssertFalse(try HistoryParts(url).load(id).isFileBacked)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scratch.path)
            XCTAssertFalse(try HistoryParts(url, temporaryDirectory: scratch).load(id).isFileBacked)
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: 1)
            try handle.close()
            XCTAssertThrowsError(try HistoryParts(url).load(id))
            parts.discardObsolete(keeping: [])
            // Revalidate bytes from the retained generation, bypassing any decoded hit.
            let reread = try ActivitySegment(validating: held.bytes, expected: id)
            XCTAssertEqual(reread.tree().expand().paths, bucket.paths)
            XCTAssertEqual(held.bytes, original.bytes)
        }
    }

    private func wideBucket() -> ActivityBucket {
        var amounts = [String: Int64]()
        for i in 1...16_384 {
            let token = String(UInt64(i) &* 0x9e3779b97f4a7c15, radix: 16)
            amounts["/r/" + token] = Int64(i)
        }
        amounts["/r"] = amounts.values.reduce(0, +)
        return ActivityBucket(paths: amounts, owners: ["/r"], folded: [], sources: [:])
    }

    func testPeriodicWriterOnlyPromotesSealedHoursAndReadOnlyLoadsStayInMemory() throws {
        try fixture { url in
            let fm = FileManager.default
            let scratch = url.deletingLastPathComponent().appendingPathComponent("private", isDirectory: true)
            try fm.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let live = SpaceActivity(root: "/r", now: start)
            var archive = live.archive(scope: [], eventID: 10, records: 1, allocated: 0, now: start + 3601)
            let hour = archive.hour
            let closed = wideBucket()
            var active = wideBucket()
            active.paths["/r"] = 123
            archive.hours[hour - 1] = closed
            archive.hours[hour] = active
            let writer = ChangeHistoryStore.Writer(temporaryDirectory: scratch)
            try writer.save(archive, to: url, periodic: true)
            let part = try XCTUnwrap(closed.version.segment)
            let probe = scratch.appendingPathComponent("probe")
            if clonefile(url.path, probe.path, 0) == 0 {
                try fm.removeItem(at: probe)
                XCTAssertTrue(part.isFileBacked)
            }
            XCTAssertFalse(try XCTUnwrap(active.version.segment).isFileBacked)
            let before = try Data(contentsOf: url)
            try writer.save(archive, to: url, periodic: true)
            XCTAssertEqual(try Data(contentsOf: url), before)
            let plain = try XCTUnwrap(ChangeHistoryStore.load(from: url)?.activity)
            let plainPart = try XCTUnwrap(plain.hours[hour - 1]?.cold)
            XCTAssertFalse(plainPart.isFileBacked)
            var wrong = plainPart.bytes
            wrong[wrong.startIndex] ^= 1
            plainPart.adoptMapping(wrong)
            XCTAssertFalse(plainPart.isFileBacked)
            let reopened = try XCTUnwrap(ChangeHistoryStore.Writer(temporaryDirectory: scratch).prepare(url).history?.activity)
            let restored = try XCTUnwrap(reopened.hours[hour - 1]?.cold)
            XCTAssertEqual(restored.isFileBacked, part.isFileBacked)
            XCTAssertEqual(restored.bytes, plainPart.bytes)
            ChangeHistoryStore.delete(at: url)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: scratch.path), [])
            XCTAssertEqual(restored.tree().expand().paths, closed.paths)
        }
    }

    func testUnvisitedComponentStillRequiresValidUTF8AndTreeStructure() throws {
        // A root and one leaf. No projection has requested either name yet.
        func segment(_ name: [UInt8], root: UInt8 = 47, children: UInt8 = 1) throws -> ActivitySegment {
            let raw = Data([2, 8, children, 1, root, 9, 0, UInt8(name.count)] + name + [2, 0])
            var length = UInt64(raw.count).littleEndian
            var bytes = Data(bytes: &length, count: 8)
            bytes.append(try (raw as NSData).compressed(using: .lzfse) as Data)
            return try ActivitySegment(validating: bytes, expected: nil)
        }
        for name: [UInt8] in [[], [47], [97, 47, 98], [0xff], [0xc0, 0xaf], [0xe2, 0x82], [0xed, 0xa0, 0x80]] {
            XCTAssertThrowsError(try segment(name))
        }
        XCTAssertThrowsError(try segment([97], root: 97))
        XCTAssertThrowsError(try segment([97], children: 2))
        for name in ["文档", "e\u{301}", "📁", "\u{FEFF}abc", "a\u{0}b"] {
            let tree = try segment(Array(name.utf8)).tree()
            XCTAssertTrue(tree.component(1).utf8.elementsEqual(name.utf8))
            XCTAssertEqual(tree.find("/" + name), 1)
        }
    }

    func testTimelineFlagsDoNotDecodeClosedSegments() throws {
        let path = "/r/unique-" + UUID().uuidString
        var bucket = ActivityBucket(paths: ["/r": 12, path: 10], owners: ["/r"], folded: [], sources: [:])
        bucket.limited = true
        let part = try ActivitySegment(bucket: bucket)
        bucket.version.publish(part)
        bucket.adoptSegment()
        XCTAssertNil(ActivitySegment.cache.find(part.id))
        XCTAssertTrue(bucket.hasOpaqueTimelineTotals)
        XCTAssertTrue(bucket.byPath.cold === part)
        XCTAssertNil(ActivitySegment.cache.find(part.id))
        XCTAssertEqual(bucket.amount(path), 10)
    }

    func testLargeSegmentKeepsOriginalSpellingsAfterProjectionAndDeletion() throws {
        try fixture { url in
            let paths = (0..<18_000).map { "/r/组-\($0 % 9)/e\u{301}-文件-📁-\($0)" }
            var amounts = [String: Int64]()
            for (i, path) in paths.enumerated() { amounts[path] = Int64(i - 9000) }
            let target = paths[17_999]
            let extras: [String: Int64] = [target: 1234]
            let bucket = ActivityBucket(paths: amounts, owners: ["/r"], folded: [],
                sources: [ActivityBucket.duplicateAllocationKey: extras])
            let saved = try ActivitySegment(bucket: bucket)
            let parts = HistoryParts(url)
            let id = try parts.save(saved)
            let original = try HistoryParts(url).load(id)
            parts.discardObsolete(keeping: [])
            XCTAssertFalse(FileManager.default.fileExists(atPath: parts.directory.path))
            let tree = original.tree()
            let projection = tree.countingEachPath()
            let targetID = try XCTUnwrap(tree.find(target))
            XCTAssertEqual(projection.nodes[targetID].bytes, 8999 + 1234)
            XCTAssertEqual(tree.nodes[targetID].bytes, 8999)
            XCTAssertEqual(tree.expand().paths, amounts)
            let exported = projection.expand()
            XCTAssertEqual(exported.paths[target], 8999 + 1234)
            DispatchQueue.concurrentPerform(iterations: 8) { worker in
                for i in stride(from: worker, to: paths.count, by: 8) {
                    let path = paths[i]
                    guard let index = tree.find(path), let other = projection.find(path),
                          index == other, tree.nodes[index].bytes == Int64(i - 9000),
                          tree.component(index).utf8.elementsEqual(path.utf8.split(separator: 47).last!) else {
                        XCTFail("Changed component or amount at row \(i)")
                        return
                    }
                }
            }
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

    func testDelayedReplayProofSurvivesIncrementalSaveWithoutChangingClosedHistory() throws {
        try fixture { url in
            let prior = SpaceActivity(root: "/r", now: start)
            prior.record(["/r/old/file": 20], source: .live, now: start + 10)
            let saved = prior.archive(scope: [], eventID: 4, records: 3, allocated: 100, now: start + 3700)
            let current = SpaceActivity(root: "/r", now: start + 3720)
            XCTAssertEqual(current.restore(saved, scope: [], eventID: 4, records: 3, allocated: 100), .exact)
            let delay = MonitoringGap(start: start + 3722, end: start + 4635)
            current.recordDeferredGap(delay)
            current.record(["/r/new/file": 30], source: .replay, now: start + 4640)
            current.caughtUp(now: start + 4642)
            let writer = ChangeHistoryStore.Writer()
            func save(_ offset: Double) throws {
                try writer.save(current.archive(scope: [], eventID: 9, records: 4, allocated: 130, now: start + offset),
                                to: url, periodic: true)
            }
            try save(4645)
            let interrupted = try XCTUnwrap(ChangeHistoryStore.load(from: url)?.activity)
            XCTAssertEqual(interrupted.gaps.count, 2)
            XCTAssertTrue(interrupted.gaps.allSatisfy { $0.replayVerifiedAt == nil })
            let base = try Data(contentsOf: url)
            let revision = current.persistenceRevision
            XCTAssertTrue(current.verifyRestartReplay(now: start + 4644, deferred: delay))
            XCTAssertGreaterThan(current.persistenceRevision, revision)
            try save(4650)
            XCTAssertEqual(try Data(contentsOf: url), base)
            let verified = try XCTUnwrap(ChangeHistoryStore.load(from: url)?.activity)
            XCTAssertEqual(verified.gaps.compactMap(\.replayVerifiedAt), [start + 4644, start + 4644])
            let reopened = restore(verified)
            let now = start + 4800
            let report = reopened.report(directory: "/r", interval: 3600, now: now)
            XCTAssertTrue(report.complete)
            XCTAssertFalse(report.gap)
            XCTAssertEqual(report.replayed, true)
            XCTAssertEqual(report.net, 30)
            XCTAssertTrue(reopened.report(directory: "/r", interval: 900, now: now).gap)
            let full = try reopened.timelineHistory(from: start, through: now, now: now).changes(in: "/r")
            XCTAssertFalse(full.coverage.incomplete)
            XCTAssertEqual(full.net, 50)
            XCTAssertEqual(full.coverage.replayed, true)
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
