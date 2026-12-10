import Foundation
import XCTest
@testable import SpaceHelperCore

final class LiveDiagnosticsTests: XCTestCase {
    @MainActor
    func testEndpointIsExclusiveAndCanBeDisabledAndReenabled() async throws {
        let directory = URL(fileURLWithPath: "/private/tmp")
            .appendingPathComponent("sh-socket-\(UUID().uuidString.prefix(12))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let endpoint = directory.appendingPathComponent("live.sock")
        let server = LiveDiagnosticsServer(endpoint: endpoint) { $0 }
        defer { server.stop() }
        let request = LiveDiagnosticsRequest(op: "status")
        func query() async throws -> LiveDiagnosticsRequest {
            let reply = try await Task.detached { try LiveDiagnostics.request(request, at: endpoint) }.value
            return try JSONDecoder().decode(LiveDiagnosticsRequest.self, from: reply)
        }

        XCTAssertThrowsError(try LiveDiagnostics.request(request, at: endpoint))
        try server.start()
        let competingServer = LiveDiagnosticsServer(endpoint: endpoint) { _ in Data() }
        XCTAssertThrowsError(try competingServer.start())
        let initial = try await query()
        XCTAssertEqual(initial.op, "status")

        server.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: endpoint.path))
        XCTAssertThrowsError(try LiveDiagnostics.request(request, at: endpoint))
        try server.start()
        let reopened = try await query()
        XCTAssertEqual(reopened.op, "status")
    }
}
