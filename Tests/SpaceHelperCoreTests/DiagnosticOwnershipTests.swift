import Foundation
import XCTest
@testable import SpaceHelperCore

final class DiagnosticOwnershipTests: XCTestCase {
    func testClearingClientNeverDeletesActiveOrRotatedAgentLogs() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = UUID().uuidString
        let ui = DiagnosticsRecorder(rotatingAt: dir.appendingPathComponent("ui-monitor-\(id).jsonl"), limitBytes: 1, enabled: true)
        let agent = DiagnosticsRecorder(rotatingAt: dir.appendingPathComponent("monitor-\(id).jsonl"), limitBytes: 1, enabled: true)
        for log in [agent, ui, agent, ui] {
            log.record(DiagnosticsEvent(category: "entry"))
            log.flush()
        }
        try DiagnosticsRecorder.clearInactive(in: dir, prefix: "ui-monitor-", except: [ui])
        try ui.clear()
        for url in [agent.url, agent.previousURL] { XCTAssertGreaterThan(try Data(contentsOf: url).count, 0) }
        try agent.clear()
        agent.record(DiagnosticsEvent(category: "after"))
        agent.flush()
        XCTAssertTrue(try String(contentsOf: agent.url, encoding: .utf8).contains("after"))
    }
}
