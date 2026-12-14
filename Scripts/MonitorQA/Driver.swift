// Compiled only into the uniquely identified integration-test application.
// The application includes the actual SwiftUI client, but drives the model via
// stdin for repeatable query measurements without any window rendering.
import Foundation
import ServiceManagement
import SpaceHelperProtocol

@main
enum Driver {
    static let build = 1
    struct Reply: Encodable {
        let ok = true
        let build: Int
        let result: Report
    }
    struct Command: Decodable {
        var op: String
        var path: String?
        var query: String?
    }

    static func main() async {
        guard CommandLine.arguments.contains("--qa") else { Pilot.main(); return }
        guard ServiceID.client.hasPrefix("com.spacehelper.MonitorQA."),
              Bundle.main.bundleIdentifier == ServiceID.client else { exit(2) }
        let agent = SMAppService.agent(plistName: ServiceID.monitor + ".plist")
        while let line = await Task.detached(operation: { readLine() }).value {
            do {
                let input = try JSONDecoder().decode(Command.self, from: Data(line.utf8))
                let value: Any
                switch input.op {
                case "quit": return
                case "register", "unregister", "registration":
                    if input.op == "register" { try agent.register() }
                    if input.op == "unregister" { try await agent.unregister() }
                    value = ["enabled": agent.status == .enabled, "approval": agent.status == .requiresApproval,
                             "registered": agent.status == .enabled || agent.status == .requiresApproval, "status": agent.status.rawValue]
                default:
                    guard let action = Request.Action(rawValue: input.op) else { throw ServiceFailure.invalid }
                    let report = try await Remote.perform(Request(action, path: input.path ?? "", search: input.query ?? ""))
                    if let error = report.error { send(["error": error]); continue }
                    var bytes = try JSONEncoder().encode(Reply(build: build, result: report))
                    bytes.append(10)
                    FileHandle.standardOutput.write(bytes)
                    continue
                }
                send(["ok": true, "build": build, "result": value])
            } catch { send(["error": error.localizedDescription]) }
        }
    }

    static func send(_ object: [String: Any]) {
        guard var bytes = try? JSONSerialization.data(withJSONObject: object) else { exit(3) }
        bytes.append(10)
        FileHandle.standardOutput.write(bytes)
    }
}
