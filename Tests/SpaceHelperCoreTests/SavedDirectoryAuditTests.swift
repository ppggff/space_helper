import Foundation
import XCTest
@testable import SpaceHelperCore

/// Opt-in offline audit. Only read disposable copies. Anonymous by default.
final class SavedDirectoryAuditTests: XCTestCase {
    private func snapshot(_ url: URL) throws -> (IndexSnapshot, [String: Int64]) {
        let snapshot = try SnapshotStore().load(from: url)
        let store = snapshot.store
        var names = [UInt32: String]()
        func directory(_ id: UInt32) -> String {
            if let known = names[id] { return known }
            let parent = store.value(.parents, id, as: Int32.self)
            guard parent >= 0 else { return snapshot.rootPath }
            let leaf = store.withNameBytes(id) { String(decoding: $0, as: UTF8.self) }
            let path = PathRules.join(directory(UInt32(parent)), leaf)
            names[id] = path
            return path
        }
        var sizes = [String: Int64]()
        for raw in store.liveRecordIDs {
            let id = UInt32(raw)
            guard store.value(.kinds, id, as: UInt8.self) == ItemKind.directory.rawValue else { continue }
            let path = directory(id)
            sizes[path] = store.value(.allocatedTotals, id, as: Int64.self)
        }
        XCTAssertEqual(sizes[snapshot.rootPath], store.totals(at: snapshot.rootPath)?.allocatedSize)
        return (snapshot, sizes)
    }

    // snapshot() reads allocatedTotals, which include the full size of every
    // path. The default activity report counts blocks shared by paths once.
    private func checkpointBucket(_ stored: ActivityBucket) -> ActivityBucket {
        stored.expanded().byPath
    }

    func testCheckpointComparisonCountsSharedBlocksAtEveryPath() {
        for delta: Int64 in [4096, -4096] {
            var minute = ActivityBucket()
            let copies = ["/root/folder/link": delta]
            minute.post(ActivityPosting(copies, root: "/root", owners: [], possiblyShared: copies, duplicate: copies),
                        source: .live, limited: false)
            XCTAssertEqual(minute.paths["/root/folder"], 0)
            XCTAssertEqual(checkpointBucket(minute).paths["/root/folder"], delta)
            XCTAssertEqual(checkpointBucket(minute).paths["/root"], delta)
            XCTAssertEqual(minute.paths["/root"], 0)
        }
    }

    func testCopiedCheckpoints() throws {
        guard let path = ProcessInfo.processInfo.environment["DIRECTORY_AUDIT_COPIES"] else {
            throw XCTSkip("Set DIRECTORY_AUDIT_COPIES to a private directory containing checkpoint copies")
        }
        let env = ProcessInfo.processInfo.environment
        let ledgerSince = try env["DIRECTORY_AUDIT_LEDGER_SINCE"].map {
            try XCTUnwrap(ISO8601DateFormatter().date(from: $0), "Use an ISO 8601 date with a time zone")
        }
        var identifiers = [String: Int]()
        func label(_ key: String) -> String {
            if env["DIRECTORY_AUDIT_SHOW_PATHS"] == "1" { return key.debugDescription }
            if identifiers[key] == nil { identifiers[key] = identifiers.count + 1 }
            return "#\(identifiers[key]!)"
        }
        let folder = URL(fileURLWithPath: path)
        let first = folder.appendingPathComponent("a.shidx")
        let last = folder.appendingPathComponent("b.shidx")
        let (a, before) = try snapshot(first)
        let (b, after) = try snapshot(last)
        let original = try XCTUnwrap(ChangeHistoryStore.load(from: ChangeHistoryStore.activityURL(for: first))?.activity)
        let history = try XCTUnwrap(ChangeHistoryStore.load(from: ChangeHistoryStore.activityURL(for: last))?.activity)
        print("Checkpoint dates \(a.savedAt) \(b.savedAt) history=\(history.saved) journalMatch=\(history.scope.first == b.fsEventsUUID) indexExclusions=\(b.excludedPaths.count) historyExclusions=\(history.scope.count - 1)")
        guard a.rootPath == b.rootPath, b.rootPath == history.root,
              a.fsEventsUUID == b.fsEventsUUID, a.excludedPaths == b.excludedPaths,
              original.root == history.root, original.scope == history.scope,
              original.fileSystemVolumeUUID == history.fileSystemVolumeUUID,
              original.began == history.began, history.scope.first == (b.fsEventsUUID ?? "unknown"),
              original.saved >= a.savedAt, original.saved <= history.saved,
              a.savedAt < b.savedAt, history.began <= a.savedAt, history.saved >= b.savedAt,
              history.saved.timeIntervalSince(a.savedAt) < 3600,
              !history.gaps.contains(where: { $0.end > a.savedAt && $0.start < b.savedAt }) else {
            return XCTFail("Need comparable checkpoints within retained minutes and uninterrupted coverage")
        }
        let start = Int(a.savedAt.timeIntervalSince1970) / 60
        let end = Int(b.savedAt.timeIntervalSince1970) / 60
        guard end > start + 1 else { return XCTFail("No complete minute between snapshots") }
        var edge = Set<String>(), restricted = Set<String>(), recorded = [String: Int64]()
        for (minute, stored) in history.minutes where (start...end).contains(minute) {
            let bucket = checkpointBucket(stored)
            if minute == start || minute == end {
                edge.formUnion(bucket.paths.keys)
            } else {
                for (key, value) in bucket.paths { recorded[key, default: 0] += value }
            }
            if let samples = bucket.sources["restricted"] { restricted.formUnion(samples.keys) }
        }
        let issues = history.unavailable.filter { (start / 60...end / 60).contains($0.key) }
            .values.reduce(into: Set<String>()) { $0.formUnion($1) }
        // More than 128 issues collapse to the root. This prevents a
        // filesystem-coverage claim, but index-to-index comparisons remain
        // meaningful for branches without supplements or endpoint failures.
        let globalWarning = issues.contains(history.root)
        let denied = issues.subtracting([history.root])
            .union(a.store.coverage.retryPaths.keys).union(b.store.coverage.retryPaths.keys)
        var ancestors = Set<String>()
        for item in denied {
            var current: String? = item
            while let key = current, ancestors.insert(key).inserted {
                current = PathRules.parentOfNormalizedPath(key)
            }
        }
        func uncertain(_ key: String) -> Bool {
            if restricted.contains(key) || ancestors.contains(key) { return true }
            var current: String? = key
            while let path = current {
                if denied.contains(path) { return true }
                current = PathRules.parentOfNormalizedPath(path)
            }
            return false
        }
        print("Index-only comparison, global coverage warning=\(globalWarning)")

        var changed = 0, boundary = 0, uncovered = 0, compared = 0, mismatches = 0, impossible = 0
        var maxError: Int64 = 0
        for key in Set(before.keys).union(after.keys) {
            let current = after[key] ?? 0
            let actual = current - (before[key] ?? 0)
            let net = recorded[key] ?? 0
            guard actual != 0 || net != 0 else { continue }
            changed += 1
            if edge.contains(key) { boundary += 1; continue }
            if uncertain(key) { uncovered += 1; continue }
            compared += 1
            if net > current { impossible += 1 }
            if actual != net {
                mismatches += 1
                if mismatches <= 10 {
                    let detail = history.minutes.keys.sorted().filter { (start...end).contains($0) }.compactMap { minute -> String? in
                        guard let bucket = history.minutes[minute].map(checkpointBucket), let value = bucket.paths[key] else { return nil }
                        let sources = bucket.sources.keys.filter { bucket.sources[$0]?[key] != nil }.sorted()
                        return "\(minute - start):\(value) \(sources)"
                    }
                    print("Mismatch id=\(label(key)) before=\(before[key] ?? 0) after=\(current) recorded=\(net) minutes=\(detail)")
                }
                maxError = max(maxError, abs(actual - net))
            }
        }
        print("Directory audit \(a.savedAt) to \(b.savedAt) directories=\(after.count) changed=\(changed) boundary=\(boundary) coverage=\(uncovered) compared=\(compared) mismatch=\(mismatches) maxErrorBytes=\(maxError) growthOverSize=\(impossible)")
        let engine = SpaceActivity(root: history.root, now: history.saved)
        engine.restore(history, scope: history.scope, eventID: history.eventID,
                       records: history.records, allocated: history.allocated)
        // A different checkpoint time or a restricted overlay can change the
        // displayed size. Flag candidates, never assert that these are errors.
        var candidates = Set<String>(), unresolved = Set<String>()
        print("History lagSeconds=\(Int(history.saved.timeIntervalSince(b.savedAt))) ledgerSince=\(ledgerSince?.description ?? "unspecified")")
        for hours in [1, 3, 6, 12, 24] {
            let span = Double(hours * 3600)
            let window = engine.directoryWindow(directory: history.root, interval: span, now: history.saved)
            let cache = AnalysisCache()
            let started = ProcessInfo.processInfo.systemUptime
            let analysis = try engine.analysis(directory: history.root, interval: span, now: history.saved,
                                               minimum: 500_000_000, options: .init(), blocked: b.store.analysisBlockedPaths(), cache: cache)
            let elapsed = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
            XCTAssertEqual(analysis.net, window.net)
            XCTAssertEqual(analysis.growth + analysis.shrinkage + analysis.unknown, window.net)
            XCTAssertEqual(Set(analysis.rows.map(\.id)).count, analysis.rows.count)
            if !analysis.truncated {
                XCTAssertEqual(analysis.rows.filter { $0.level == 0 }.map(\.delta).reduce(0, +), window.net)
            }
            let warmStart = ProcessInfo.processInfo.systemUptime
            let regrouped = try engine.analysis(directory: history.root, interval: span, now: history.saved,
                minimum: 100_000_000, options: .init(direction: .growth), blocked: b.store.analysisBlockedPaths(),
                cache: cache, reuse: true)
            let warm = Int((ProcessInfo.processInfo.systemUptime - warmStart) * 1000)
            XCTAssertEqual(regrouped.net, analysis.net)
            if !regrouped.truncated {
                XCTAssertEqual(regrouped.rows.filter { $0.level == 0 }.map(\.delta).reduce(0, +), analysis.growth)
            }
            print("Analysis audit warmMs=\(warm) hours=\(hours) rows=\(analysis.rows.count) truncated=\(analysis.truncated) milliseconds=\(elapsed)")
            let rows = window.locate(in: b.store, minimum: 500_000_000)
            var whole = 0, over = 0, disagreement = 0, partialOver = 0, missing = 0
            var selected = [ActivityBucket]()
            let range = engine.readReport(directory: history.root, interval: span, summaryOnly: false,
                                          now: history.saved, includeTrend: false) { selected.append($0) }
            let fromHour = Int(range.from.timeIntervalSince1970) / 3600
            var issues = Set(b.store.coverage.retryPaths.keys)
            for (hour, paths) in history.unavailable where (fromHour...history.hour).contains(hour) {
                issues.formUnion(paths.subtracting([history.root]))
            }
            var reasons = [DirectoryAuditEvidence.Reason: Int]()
            for key in rows.keys.sorted() {
                guard let row = rows[key] else { continue }
                let bytes: Int64
                if row.remainder {
                    guard let size = row.remainingTotals?.allocatedSize else { missing += 1; continue }
                    bytes = size
                } else {
                    whole += 1
                    let normal = engine.report(directory: key, interval: span, now: history.saved, includeTrend: false)
                    if row.delta != normal.net { disagreement += 1 }
                    guard let size = after[key] else { missing += 1; continue }
                    bytes = size
                }
                guard row.delta > bytes else { continue }
                if row.remainder { partialOver += 1 } else { over += 1 }
                candidates.insert(key)
                // The scope root only lists surviving changed direct files.
                // Its inclusive history cannot be used to explain that subset.
                if key == history.root && row.remainder {
                    unresolved.insert(key)
                    reasons[.unresolved, default: 0] += 1
                    print("Candidate h=\(hours) id=\(label(key)) kind=direct reason=unresolved delta=\(row.delta) indexed=\(bytes)")
                    continue
                }
                let scope = DirectoryAuditEvidence.Scope(key, listed: row.remainder ? Set(rows.keys) : [])
                let finding = DirectoryAuditEvidence(scope: scope, delta: row.delta, indexed: bytes,
                    checkpoint: b.savedAt, from: range.from, history: history,
                    selected: selected, unavailable: issues, ledgerSince: ledgerSince)
                reasons[finding.reason, default: 0] += 1
                if finding.reason == .unresolved { unresolved.insert(key) }
                let kind = row.remainder ? "remainder" : "whole"
                print("Candidate h=\(hours) id=\(label(key)) kind=\(kind) reason=\(finding.reason.rawValue) " +
                      "delta=\(row.delta) indexed=\(bytes) excess=\(finding.excess) restrictedBytes=\(finding.restricted) " +
                      "coverage=\(finding.affectedByCoverage) sameMinute=\(finding.boundary) laterMinutes=\(finding.later) " +
                      "gap=\(finding.crossesGap) beforeGap=\(finding.beforeGap.map(String.init) ?? "NA") " +
                      "beforeLedger=\(finding.beforeLedger.map(String.init) ?? "NA")")
            }
            let counts = DirectoryAuditEvidence.Reason.allCases.map { "\($0.rawValue)=\(reasons[$0, default: 0])" }
            print("Candidate evidence h=\(hours) " + counts.joined(separator: " "))
            XCTAssertEqual(reasons.values.reduce(0, +), over + partialOver)
            print("Rapid audit hours=\(hours) whole=\(whole) disagreement=\(disagreement) overCandidates=\(over) remainders=\(rows.count - whole) partialOver=\(partialOver) missingSizes=\(missing)")
            XCTAssertEqual(disagreement, 0)
        }
        print("Across windows distinctCandidatePaths=\(candidates.count) unresolvedInAnyWindow=\(unresolved.count)")
        XCTAssertGreaterThan(compared, 0, "No comparable changes")
        XCTAssertEqual(mismatches, 0)
        XCTAssertEqual(impossible, 0)
    }
}
