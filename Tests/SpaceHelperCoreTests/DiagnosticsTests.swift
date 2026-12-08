import XCTest
@testable import SpaceHelperCore

final class DiagnosticsTests: XCTestCase {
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
        let shallow = try XCTUnwrap(events.last { $0.category == "shallow_reconcile" })
        XCTAssertEqual(shallow.records, 1)
        for key in ["readMilliseconds", "diffMilliseconds"] {
            let milliseconds = try XCTUnwrap(shallow.details[key].flatMap(Double.init))
            XCTAssertGreaterThanOrEqual(milliseconds, 0)
        }
        let categories = Set(events.map(\.category))
        XCTAssertTrue(categories.isSuperset(of: ["start", "initial_scan", "events", "stop"]))
        XCTAssertEqual(events.first { $0.category == "events" }?.events, 1)
        XCTAssertEqual(events.first { $0.category == "initial_scan" }?.records, 1)
    }
}
