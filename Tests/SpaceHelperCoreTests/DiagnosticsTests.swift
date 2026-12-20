import XCTest
@testable import SpaceHelperCore

final class DiagnosticsTests: XCTestCase {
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
}
