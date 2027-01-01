import XCTest
@testable import SpaceHelperCore

final class DiagnosticsTests: XCTestCase {
    func testSmallDirectoryChangesAreNeverCombined() throws {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let root = folder.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("monitor.jsonl")
        let recorder = DiagnosticsRecorder(rotatingAt: url, limitBytes: 100_000, enabled: true,
                                           summarizeReconciliations: true)
        let records = try DirectoryScanner().scan(root: root.path).records
        let store = IndexStore(rootPath: root.path, records: records)
        let index = IndexController(rootPath: root.path, store: store, diagnostics: recorder)
        let file = root.appendingPathComponent("child")
        try Data([1, 2, 3]).write(to: file)
        index.process([FileSystemEvent(path: root.path, flags: 0, eventID: 1)])
        XCTAssertNotNil(index.withStore { $0.record(at: file.path) })
        try FileManager.default.removeItem(at: file)
        index.process([FileSystemEvent(path: root.path, flags: 0, eventID: 2)])
        XCTAssertNil(index.withStore { $0.record(at: file.path) })
        recorder.flush()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let events = try Data(contentsOf: url).split(separator: 10).map { try decoder.decode(DiagnosticsEvent.self, from: $0) }
        let changes = events.filter { $0.category == "shallow_reconcile" }
        XCTAssertEqual(changes.count, 2)
        XCTAssertTrue(changes.allSatisfy { ($0.revision ?? 0) > 0 })
    }

    func testRoutineReconciliationTotalsPreserveEventsExceptionsAndIncidentLog() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("monitor.jsonl")
        let recorder = DiagnosticsRecorder(rotatingAt: url, limitBytes: 1_000_000, enabled: true,
                                           preserveIncidents: true, summarizeReconciliations: true)
        let now = Date()
        var row = DiagnosticsEvent(category: "deep_reconcile")
        row.records = 8
        row.directories = 2
        row.date = now
        row.revision = 0
        row.details = ["installRoute": "direct", "knownRecords": "8", "unreadableBranches": "0",
                       "replayedEvents": "0", "compactedReplay": "false", "receivedRootScanHint": "false",
                       "promotedRootToDeepScan": "false"]
        for i in 1...4 {
            row.durationMilliseconds = Double(i)
            recorder.record(row)
            var event = DiagnosticsEvent(category: "events")
            event.date = now
            event.eventID = UInt64(i)
            event.details = ["failed": "false", "fullRebuild": "false", "source": "live"]
            recorder.record(event)
        }
        for key in ["unreadableBranches", "replayedEvents", "compactedReplay", "receivedRootScanHint", "promotedRootToDeepScan"] {
            var special = row
            special.details[key] = "1"
            recorder.record(special)
        }
        row.revision = 2
        recorder.record(row)
        row.revision = 0
        row.durationMilliseconds = 50
        recorder.record(row)
        row.durationMilliseconds = 1
        row.records = 4096
        recorder.record(row)
        row.records = 8
        recorder.record(row, preserve: true)
        recorder.record(DiagnosticsEvent(category: "delivery_lost"), preserve: true)
        recorder.flush()

        func read(_ file: URL) throws -> [DiagnosticsEvent] {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try Data(contentsOf: file).split(separator: 10).map { try decoder.decode(DiagnosticsEvent.self, from: $0) }
        }
        let log = try read(url)
        XCTAssertEqual(log.filter { $0.category == "events" }.compactMap(\.eventID), [1, 2, 3, 4])
        let totals = try XCTUnwrap(log.first { $0.category == "deep_reconcile_summary" })
        XCTAssertEqual(totals.details["samples"], "4")
        XCTAssertEqual(totals.details["maxMilliseconds"], "4.0")
        XCTAssertEqual(totals.durationMilliseconds, 10)
        XCTAssertEqual(totals.records, 32)
        XCTAssertEqual(totals.directories, 8)
        XCTAssertEqual(log.filter { $0.category == "deep_reconcile" }.count, 9)
        XCTAssertEqual(log.last?.category, "delivery_lost")
        let incidents = try read(folder.appendingPathComponent("incidents-monitor.jsonl"))
        XCTAssertEqual(incidents.map(\.category), ["deep_reconcile", "delivery_lost"])
    }

    func testBufferedMonitorDrainsOnDisableAndCannotRecreateClearedRecords() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("monitor.jsonl")
        let recorder = DiagnosticsRecorder(rotatingAt: url, limitBytes: 1, enabled: true, summarizeReconciliations: true)
        var sample = DiagnosticsEvent(category: "shallow_reconcile")
        sample.records = 10
        sample.revision = 0
        sample.durationMilliseconds = 0.5
        recorder.record(sample)
        recorder.record(sample)
        sample.revision = 1
        recorder.record(sample)
        recorder.setEnabled(false)
        recorder.record(DiagnosticsEvent(category: "ignored"))
        recorder.flush()
        let compact = try String(contentsOf: recorder.previousURL, encoding: .utf8)
        XCTAssertTrue(compact.contains("shallow_reconcile_summary"))
        XCTAssertFalse(compact.contains("ignored"))
        let changed = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(changed.contains("\"shallow_reconcile\""))
        XCTAssertTrue(changed.contains("\"revision\":1"))
        recorder.setEnabled(true)
        sample.revision = 0
        var event = DiagnosticsEvent(category: "events")
        event.details = ["failed": "false", "fullRebuild": "false"]
        event.eventID = 123
        recorder.record(event)
        recorder.record(sample)
        try recorder.clear()
        recorder.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: recorder.previousURL.path))
        for id in 1...2 {
            event.eventID = UInt64(id)
            recorder.record(event)
        }
        recorder.flush()
        let previous = try String(contentsOf: recorder.previousURL, encoding: .utf8)
        let current = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(previous.contains("\"eventID\":1,") || previous.contains("\"eventID\":1}"))
        XCTAssertTrue(current.contains("\"eventID\":2"))
        XCTAssertFalse((previous + current).contains("123"))
    }

    func testRotatingLogCanBeDisabledClearedAndResumed() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("diagnostics-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("events.jsonl")
        let recorder = DiagnosticsRecorder(rotatingAt: url, limitBytes: 100, enabled: false)
        recorder.record(DiagnosticsEvent(category: "disabled"))
        recorder.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        recorder.setEnabled(true)
        recorder.record(DiagnosticsEvent(category: "first"))
        recorder.record(DiagnosticsEvent(category: "second"))
        recorder.setEnabled(false)
        recorder.record(DiagnosticsEvent(category: "ignored"))
        recorder.flush()
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("second"))
        XCTAssertTrue(try String(contentsOf: recorder.previousURL, encoding: .utf8).contains("first"))
        XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains("ignored"))

        recorder.setEnabled(true)
        try recorder.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: recorder.previousURL.path))
        recorder.record(DiagnosticsEvent(category: "after-clear"))
        recorder.flush()
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("after-clear"))
    }

    func testControllerWritesStructuredDiagnosticsWithoutPaths() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("space-helper-diagnostics-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let log = root.deletingLastPathComponent().appendingPathComponent("diagnostics-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: log) }
        let recorder = try DiagnosticsRecorder(url: log)
        let controller = IndexController(rootPath: root.path, diagnostics: recorder)
        try controller.start()
        let file = root.appendingPathComponent("private-name.txt")
        try Data("content".utf8).write(to: file)
        controller.process([FileSystemEvent(path: file.path, flags: 0x100, eventID: 1)])
        controller.process([FileSystemEvent(path: root.path, flags: 0, eventID: 2)])
        controller.process((0..<256).map {
            FileSystemEvent(path: root.path + "/gone-\($0)", flags: 0x200, eventID: UInt64($0 + 3))
        })
        controller.stop()
        recorder.flush()

        let text = try String(contentsOf: log, encoding: .utf8)
        XCTAssertFalse(text.contains(file.path))
        XCTAssertFalse(text.contains(file.lastPathComponent))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let events = try text.split(separator: "\n").map {
            try decoder.decode(DiagnosticsEvent.self, from: Data($0.utf8))
        }
        XCTAssertEqual(events.first { $0.category == "start" }?.details["initialScanReason"], "emptyIndex")
        let shallow = try XCTUnwrap(events.last { $0.category == "shallow_reconcile" })
        XCTAssertEqual(shallow.records, 1)
        for key in ["readMilliseconds", "diffMilliseconds"] {
            let milliseconds = try XCTUnwrap(shallow.details[key].flatMap(Double.init))
            XCTAssertGreaterThanOrEqual(milliseconds, 0)
        }
        let batch = try XCTUnwrap(events.first { $0.category == "events" && $0.events == 256 })
        let phases = ["plan", "preload", "apply", "removal", "parent", "enqueueDeep", "shallow"]
        let elapsed = try phases.map { try XCTUnwrap(batch.details[$0 + "Milliseconds"].flatMap(Double.init)) }
        XCTAssertTrue(elapsed.allSatisfy { $0 >= 0 })
        XCTAssertEqual(elapsed.reduce(0, +), try XCTUnwrap(batch.durationMilliseconds), accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(batch.details["threadCPUMilliseconds"].flatMap(Double.init)), 0)
        for key in ["coldLookupDirectories", "coldLookupRows", "compactLookupDirectories"] {
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(batch.details[key].flatMap(Int.init), key), 0)
        }
        for key in ["preloadProcessRunnableMilliseconds", "preloadProcessPageWaitMilliseconds"] {
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(batch.details[key].flatMap(Double.init), key), 0)
        }
        XCTAssertFalse(text.contains("gone-"))
        let categories = Set(events.map(\.category))
        XCTAssertTrue(categories.isSuperset(of: ["start", "initial_scan", "events", "stop"]))
        XCTAssertEqual(events.first { $0.category == "events" }?.events, 1)
        XCTAssertEqual(events.first { $0.category == "initial_scan" }?.records, 1)
    }
}

extension DiagnosticsTests {
    func testIncidentsSurviveDetailRotationAndRespectCleanupAndDisable() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let name = "monitor-\(UUID().uuidString).jsonl"
        let url = folder.appendingPathComponent(name)
        let incident = folder.appendingPathComponent("incidents-" + name)
        let recorder = DiagnosticsRecorder(rotatingAt: url, limitBytes: 1, enabled: true, preserveIncidents: true)
        recorder.record(DiagnosticsEvent(category: "actionable"), preserve: true)
        for _ in 0..<5 { recorder.record(DiagnosticsEvent(category: "routine")) }
        recorder.setEnabled(false)
        recorder.record(DiagnosticsEvent(category: "disabled"), preserve: true)
        recorder.flush()
        XCTAssertFalse(try String(contentsOf: recorder.previousURL, encoding: .utf8).contains("actionable"))
        let retained = try String(contentsOf: incident, encoding: .utf8)
        XCTAssertTrue(retained.contains("actionable"))
        XCTAssertFalse(retained.contains("routine"))
        XCTAssertFalse(retained.contains("disabled"))
        try DiagnosticsRecorder.clearInactive(in: folder, prefix: "monitor-", except: [recorder])
        XCTAssertTrue(FileManager.default.fileExists(atPath: incident.path))
        try recorder.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: incident.path))
    }

    func testMinimumHistorySurvivesRotationRestartAndClear() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("events.jsonl")
        func write(_ names: [String]) -> DiagnosticsRecorder {
            let recorder = DiagnosticsRecorder(rotatingAt: url, limitBytes: 1, enabled: true, minimumHistory: 3600)
            for name in names { recorder.record(DiagnosticsEvent(category: name)) }
            recorder.flush()
            recorder.setEnabled(false)
            recorder.flush()
            return recorder
        }
        let previous = write(["first", "second", "third"]).previousURL
        func contents(_ file: URL) throws -> String { try String(contentsOf: file, encoding: .utf8) }
        XCTAssertTrue(try contents(previous).contains("first"))
        _ = write(["fourth"])
        XCTAssertTrue(try contents(previous).contains("first"))
        XCTAssertTrue(try contents(url).contains("second"))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3601)], ofItemAtPath: previous.path)
        let recorder = write(["fifth"])
        XCTAssertTrue(try contents(previous).contains("second"))
        XCTAssertTrue(try contents(previous).contains("fourth"))
        XCTAssertTrue(try contents(url).contains("fifth"))
        try recorder.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: previous.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    /// Busy hours push whole days out of the detailed log. Every save, start
    /// and stop has to stay readable afterwards.
    func testControllerKeepsLifecycleRecordsAcrossRotation() throws {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = folder.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let log = folder.appendingPathComponent("monitor.jsonl")
        let recorder = DiagnosticsRecorder(rotatingAt: log, limitBytes: 1, enabled: true, preserveIncidents: true)
        let controller = IndexController(rootPath: root.path, diagnostics: recorder)
        controller.configurePersistence(at: folder.appendingPathComponent("index.shidx"))
        try controller.start()
        for id in 1...3 {
            let file = root.appendingPathComponent("file-\(id)")
            try Data("content".utf8).write(to: file)
            controller.process([FileSystemEvent(path: file.path, flags: 0x100, eventID: UInt64(id))])
            try controller.flushCheckpoint()
        }
        controller.stop()
        recorder.flush()
        let kept = try String(contentsOf: folder.appendingPathComponent("incidents-monitor.jsonl"), encoding: .utf8)
        func count(_ category: String) -> Int { kept.components(separatedBy: "\"category\":\"\(category)\"").count - 1 }
        XCTAssertEqual(count("start"), 1)
        XCTAssertGreaterThanOrEqual(count("save"), 3)
        XCTAssertEqual(count("stop"), 1)
        XCTAssertEqual(count("events"), 0)
    }
}

extension DiagnosticsTests {
    func testSlowBatchTailSeparatesHistoryWaitFromCommitWithoutPaths() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let recorder = try DiagnosticsRecorder(url: file)
        let timing = EventTailTiming()
        let tick = DispatchTime.now().uptimeNanoseconds
        timing.recorded = tick
        timing.scheduled = tick
        timing.accountingStarted = tick
        let root = "/private-name"
        let activity = SpaceActivity(root: root)
        let store = IndexStore(rootPath: root)
        store.activity = activity
        let owns = store.beginActivityBatch(source: .live)
        store.finishActivityBatch(owns, timing: timing)
        XCTAssertNotNil(timing.clonesFinished)
        activity.record([root + "/private-file": 10], source: .live, timing: timing)
        XCTAssertNotNil(timing.historyAcquired)
        Thread.sleep(forTimeInterval: 0.06)
        timing.historyFinished = DispatchTime.now().uptimeNanoseconds
        timing.finish(to: recorder, count: 2, cursor: 7, source: .live)
        recorder.flush()
        let data = try Data(contentsOf: file)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("private-"))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let event = try decoder.decode(DiagnosticsEvent.self, from: data)
        XCTAssertEqual(event.category, "event_batch_tail")
        let start = try XCTUnwrap(event.details["startUptime"].flatMap(Double.init))
        let end = try XCTUnwrap(event.details["endUptime"].flatMap(Double.init))
        XCTAssertEqual(try XCTUnwrap(event.durationMilliseconds), (end - start) * 1000, accuracy: 0.01)
        XCTAssertEqual(event.eventID, 7)
        XCTAssertEqual(event.events, 2)
        XCTAssertNotNil(event.details["historyLockWaitMilliseconds"])
        XCTAssertGreaterThanOrEqual(Double(event.details["historyCommitMilliseconds"] ?? "") ?? 0, 50)
        XCTAssertNotNil(event.details["threadCPUMilliseconds"])
        let stages = event.details.filter { $0.key.hasSuffix("Milliseconds") && $0.key != "threadCPUMilliseconds" }
        XCTAssertEqual(stages.values.compactMap(Double.init).reduce(0, +), try XCTUnwrap(event.durationMilliseconds), accuracy: 0.01)
    }
}
