import Foundation
import XCTest
@testable import SpaceHelperCore

/// Independent endpoint oracle. No history, directory rollups or change events
/// are used to compute the expected balances.
private struct Endpoint {
    var directories = Set<String>()
    var files = [String: Int64]()

    init(_ store: IndexStore) {
        store.forEachRecord { item in
            if item.kind == .directory { directories.insert(item.path) }
            if item.kind == .file { files[item.path] = Int64(item.allocatedSize) }
        }
    }

    func bytes(_ directory: String, excluding: [String] = []) -> Int64 {
        files.reduce(0) { sum, pair in
            guard pair.key.hasPrefix(directory + "/"),
                  !excluding.contains(where: { pair.key.hasPrefix($0 + "/") }) else { return sum }
            return sum + pair.value
        }
    }
}

extension DirectoryAccuracyTests {
    func testNestedRowsSubtractOnceBeforeDirectionFilteringAndRefreshOverlays() throws {
        let store = IndexStore(rootPath: "/r", records: [
            item("/r", 1), item("/r/a", 2), item("/r/a/b", 3), item("/r/a/b/c", 4),
            item("/r/a/unchanged", 5, 300), item("/r/a/b/f", 6, 500)
        ])
        let history = SpaceActivity(root: "/r")
        store.activity = history
        XCTAssertTrue(store.apply(item("/r/a/add", 7, 100)))
        XCTAssertTrue(store.apply(item("/r/a/b/f", 6, 100)))
        XCTAssertTrue(store.apply(item("/r/a/b/c/f", 8, 200)))
        let window = history.directoryWindow(directory: "/r", interval: 604_800, now: Date())
        let incomplete = window.resolvedRows(in: store, minimum: 50) { rows in
            rows.filter { $0.id != "/r/a/b" }
        }
        XCTAssertNil(incomplete.rows.first { $0.id == "/r/a" }?.totals)
        for extra in [Int64(0), 60, 0] {
            let resolved = window.resolvedRows(in: store, minimum: 50) { rows in
                rows.map { row in
                    var totals = row.totals!
                    if row.id != "/r/a/b/c" { totals.allocatedSize += extra }
                    return SearchResult(metadata: row.metadata, totals: totals)
                }
            }
            let entries = resolved.entries
            XCTAssertEqual(entries.mapValues(\.delta), ["/r/a": 100, "/r/a/b": -400, "/r/a/b/c": 200])
            let growing = resolved.rows.filter { entries[$0.id]!.delta > 0 }
            XCTAssertEqual(growing.count, 2)
            let rest = try XCTUnwrap(growing.first { $0.id == "/r/a" }?.totals)
            XCTAssertEqual(rest.allocatedSize, 400)
            XCTAssertEqual(rest.fileCount, 2)
            XCTAssertEqual(rest.directoryCount, 1) // The remaining folder itself.
            XCTAssertEqual(entries["/r/a/b"]?.remainingTotals?.allocatedSize, 100 + extra)
        }
    }

    func testSmartModeWithFoldedDetailKeepsEightGBInScope() throws {
        let store = IndexStore(rootPath: "/r", records: [
            item("/r", 1), item("/r/a", 2), item("/r/a/big", 3), item("/r/noise", 4)
        ])
        let history = SpaceActivity(root: "/r")
        store.activity = history
        XCTAssertTrue(store.apply(item("/r/a/early", 5, 4 * gb)))
        XCTAssertTrue(store.apply(item("/r/a/big/f", 6, 6 * gb)))
        let batch = store.beginActivityBatch(source: .live)
        for i in 0..<ActivityBatch.fileBudget {
            XCTAssertTrue(store.apply(item("/r/noise/f\(i)", UInt64(i + 100), 4096)))
        }
        XCTAssertTrue(store.apply(item("/r/a/late", 7, 4 * gb)))
        store.finishActivityBatch(batch)
        let window = history.directoryWindow(directory: "/r", interval: 604_800, now: Date())
        let rows = window.locate(in: store, minimum: 500_000_000)
        let row = try XCTUnwrap(rows["/r/a"])
        XCTAssertTrue(row.remainder)
        XCTAssertEqual(history.report(directory: "/r/a", interval: 604_800).net, 14 * gb)
        XCTAssertEqual(store.totals(at: "/r/a")?.allocatedSize, 14 * gb)
        XCTAssertEqual(rows["/r/a/big"]?.delta, 6 * gb)
        XCTAssertEqual(row.delta, 8 * gb)
        XCTAssertEqual(row.remainingTotals?.allocatedSize, 8 * gb)
    }

    func testDepthLimitKeepsEightGBInScope() throws {
        let store = IndexStore(rootPath: "/r", records: [
            item("/r", 1), item("/r/a", 2), item("/r/a/big", 3),
            item("/r/a/x", 4), item("/r/a/y", 5)
        ])
        let history = SpaceActivity(root: "/r")
        store.activity = history
        XCTAssertTrue(store.apply(item("/r/a/direct", 6, 4 * gb)))
        XCTAssertTrue(store.apply(item("/r/a/big/f", 7, 6 * gb)))
        XCTAssertTrue(store.apply(item("/r/a/x/f", 8, 2 * gb)))
        XCTAssertTrue(store.apply(item("/r/a/y/f", 9, 2 * gb)))
        let window = history.directoryWindow(directory: "/r", interval: 604_800, now: Date())
        let threshold = UInt64(3 * gb)
        let limited = window.locate(in: store, minimum: threshold, maxDepth: 2)
        let row = try XCTUnwrap(limited["/r/a"])
        XCTAssertTrue(row.remainder)
        XCTAssertEqual(row.delta, 8 * gb)
        XCTAssertEqual(limited["/r/a/big"]?.delta, 6 * gb)
        XCTAssertEqual(history.report(directory: "/r/a", interval: 604_800).net, 14 * gb)
        XCTAssertEqual(store.totals(at: "/r/a")?.allocatedSize, 14 * gb)
        let full = window.locate(in: store, minimum: threshold)
        XCTAssertEqual(full["/r/a"]?.remainingTotals?.allocatedSize, 8 * gb)
        XCTAssertEqual(row.remainingTotals?.allocatedSize, 8 * gb)
    }

    func testDiskAllocationAndReplayAcrossHourBoundary() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("cache")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let scanner = DirectoryScanner()
        let store = IndexStore(rootPath: root.path, records: try [root, folder].map {
            try XCTUnwrap(scanner.metadata(at: $0.path))
        })
        let before = Endpoint(store)
        let url = folder.appendingPathComponent("sample")
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let history = SpaceActivity(root: root.path, now: start)
        var previous: Int64 = 0
        for (offset, count) in [(3599, 524288), (3601, 131072)] {
            try Data(repeating: 17, count: count).write(to: url)
            var info = stat()
            XCTAssertEqual(lstat(url.path, &info), 0)
            let bytes = Int64(info.st_blocks) * 512
            XCTAssertTrue(store.apply(try XCTUnwrap(scanner.metadata(at: url.path))))
            XCTAssertEqual(store.totals(at: folder.path)?.allocatedSize, bytes)
            history.record([url.path: bytes - previous], source: .replay, now: start + Double(offset))
            previous = bytes
        }
        let end = start + 10800
        let archive = history.archive(scope: [], eventID: 1, records: store.recordCount, allocated: previous, now: end)
        let saved = try JSONDecoder().decode(ActivityArchive.self, from: JSONEncoder().encode(archive))
        let restored = SpaceActivity(root: root.path, now: end)
        restored.restore(saved, scope: [], eventID: 1, records: store.recordCount, allocated: previous)
        check(store, restored, since: before, interval: 10800, now: end)
        let resumed = SpaceActivity(root: root.path, now: end + 120)
        resumed.restore(saved, scope: [], eventID: 1, records: store.recordCount, allocated: previous)
        resumed.setIssues([folder.path], now: end + 120)
        let report = resumed.report(directory: folder.path, interval: 10800, now: end + 120)
        XCTAssertTrue(report.gap)
        XCTAssertTrue(report.incompleteCoverage)
        XCTAssertFalse(report.complete)
    }
}

final class DirectoryAccuracyTests: XCTestCase {
    private let gb: Int64 = 1_000_000_000
    private func item(_ path: String, _ id: UInt64, _ bytes: Int64? = nil) -> FileMetadata {
        let size = UInt64(bytes ?? 0)
        return FileMetadata(path: path, name: PathRules.name(of: path),
            identity: FileIdentity(deviceID: 1, fileID: id), physicalDeviceID: 1,
            kind: bytes == nil ? .directory : .file, logicalSize: size, allocatedSize: size,
            dataAllocatedSize: size, linkCount: 1, cloneID: nil, cloneReferenceCount: 1,
            flags: 0, extendedFlags: 0, modificationSeconds: 0, modificationNanoseconds: 0)
    }

    private func check(_ store: IndexStore, _ history: SpaceActivity, since before: Endpoint,
                       interval: TimeInterval = 604_800, now: Date = Date()) {
        let after = Endpoint(store)
        let all = before.directories.union(after.directories)
        for path in all {
            let expected = after.bytes(path) - before.bytes(path)
            let report = history.report(directory: path, interval: interval, now: now)
            XCTAssertEqual(store.totals(at: path)?.allocatedSize ?? 0, after.bytes(path), path)
            XCTAssertEqual(report.net, expected, path)
            XCTAssertLessThanOrEqual(report.net, after.bytes(path), path)
            let window = history.directoryWindow(directory: path, interval: interval, now: now)
            XCTAssertEqual(window.net, expected, path)
            let children = all.filter { PathRules.parentOfNormalizedPath($0) == path }
            var direct = expected
            for child in children {
                let change = after.bytes(child) - before.bytes(child)
                XCTAssertEqual(report.children[child] ?? 0, change, child)
                direct -= change
            }
            let listed = report.children.filter { !children.contains($0.key) }.values.reduce(0, +)
            if !report.limited { XCTAssertEqual(listed, direct, path) }
            guard after.directories.contains(path) else { continue }
            for (smart, depth) in [(true, nil as Int?), (false, nil), (false, 1)] {
                let rows = window.locate(in: store, minimum: 1, smart: smart, maxDepth: depth)
                for (key, row) in rows {
                    if key == path {
                        // The scope root only lists still-indexed direct files.
                        let surviving = after.files.filter { PathRules.parentOfNormalizedPath($0.key) == path }
                        let delta = surviving.reduce(Int64(0)) { $0 + $1.value - (before.files[$1.key] ?? 0) }
                        XCTAssertEqual(row.delta, delta, key)
                        continue
                    }
                    let excluded = rows.keys.filter { $0.hasPrefix(key + "/") }
                    let current = after.bytes(key, excluding: excluded)
                    let previous = before.bytes(key, excluding: excluded)
                    XCTAssertEqual(row.delta, current - previous, key)
                    XCTAssertLessThanOrEqual(row.delta, current, key)
                    XCTAssertEqual(row.remainder, !excluded.isEmpty, key)
                    if row.remainder { XCTAssertEqual(row.remainingTotals?.allocatedSize, current, key) }
                }
            }
        }
    }

    func testGrowthTruncationReplacementAndDeletedBranches() throws {
        let store = IndexStore(rootPath: "/r", records: [
            item("/r", 1), item("/r/a", 2), item("/r/b", 3), item("/r/a/cache", 4),
            item("/r/b/old", 5, 4 * gb), item("/r/a/config", 6, gb)
        ])
        let baseline = Endpoint(store)
        let history = SpaceActivity(root: "/r")
        store.activity = history
        XCTAssertTrue(store.apply(item("/r/a/cache/f", 7, 8 * gb)))
        check(store, history, since: baseline)
        XCTAssertTrue(store.apply(item("/r/a/cache/f", 7, 4 * gb)))
        XCTAssertTrue(store.remove(at: "/r/b/old"))
        XCTAssertEqual(history.report(directory: "/r", interval: 604_800).net, 0)
        let window = history.directoryWindow(directory: "/r", interval: 604_800, now: Date())
        let rows = window.locate(in: store, minimum: UInt64(gb))
        XCTAssertEqual(rows["/r/a/cache"]?.delta, 4 * gb)
        XCTAssertEqual(rows["/r/b"]?.delta, -4 * gb)
        check(store, history, since: baseline)
        XCTAssertTrue(store.apply(item("/r/a/config", 6, 0)))
        XCTAssertTrue(store.move(from: "/r/a/cache", to: "/r/b/tmp", metadata: item("/r/b/tmp", 4)))
        check(store, history, since: baseline)
        XCTAssertTrue(store.remove(at: "/r/b"))
        check(store, history, since: baseline)
        XCTAssertTrue(store.apply(item("/r/b", 10)))
        XCTAssertTrue(store.apply(item("/r/b/old", 11, 2 * gb)))
        check(store, history, since: baseline)
    }

    func testFileBudgetAndNestedRemainder() {
        let store = IndexStore(rootPath: "/r", records: [item("/r", 1), item("/r/a", 2), item("/r/a/sub", 3)])
        let baseline = Endpoint(store)
        let history = SpaceActivity(root: "/r")
        store.activity = history
        let owner = store.beginActivityBatch(source: .replay)
        for i in 0..<8300 {
            XCTAssertTrue(store.apply(item("/r/a/f\(i)", UInt64(i + 100), 4096)))
        }
        XCTAssertTrue(store.apply(item("/r/a/sub/file", 4, gb)))
        store.finishActivityBatch(owner)
        let rows = history.directoryWindow(directory: "/r", interval: 604_800, now: Date()).locate(in: store, minimum: 1)
        XCTAssertEqual(rows["/r/a"]?.delta, 8300 * 4096)
        XCTAssertEqual(rows["/r/a/sub"]?.delta, gb)
        check(store, history, since: baseline)
    }
}
