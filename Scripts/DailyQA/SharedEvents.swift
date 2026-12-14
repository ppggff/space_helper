import Darwin
import Foundation
import SpaceHelperCore
import SpaceHelperEngine

func descriptorCount() -> Int {
    (0..<1024).reduce(0) { $0 + (fcntl(Int32($1), F_GETFD) != -1 ? 1 : 0) }
}

let base = URL(fileURLWithPath: CommandLine.arguments[1])
let restored = CommandLine.arguments[2] == "restored"
let storage = base.appendingPathComponent("state")
let roots = (0..<101).map { base.appendingPathComponent("test-\($0)") }
let shared = SharedFSEvents(roots: roots.map(\.path))
let fm = FileManager.default
try fm.createDirectory(at: storage, withIntermediateDirectories: true)
var limit = rlimit()
precondition(getrlimit(RLIMIT_NOFILE, &limit) == 0)
limit.rlim_cur = min(limit.rlim_cur, 256)
precondition(setrlimit(RLIMIT_NOFILE, &limit) == 0)
let engines = try roots.map { root in
    if !restored { try fm.createDirectory(at: root, withIntermediateDirectories: false) }
    return try MonitoringEngine(root: root.path, storage: storage, sharedEvents: shared)
}
precondition(shared.streamCount == 1)
let prior: Int64 = restored ? 2 : 0
precondition(engines.allSatisfy { $0.measurement()?.files == prior })
// Outlast the controller's short registration checks for newly created paths.
Thread.sleep(forTimeInterval: 6)
let bytes = Data(repeating: 1, count: 16384)
for root in roots { try bytes.write(to: root.appendingPathComponent(restored ? "second" : "first")) }
let deadline = Date().addingTimeInterval(20)
var good = 0
repeat {
    Thread.sleep(forTimeInterval: 0.25)
    good = engines.filter { $0.measurement()?.files == prior + 1 }.count
} while good != roots.count && Date() < deadline
print(CommandLine.arguments[2], "matching", good, "descriptors", descriptorCount(), "streams", shared.streamCount)
precondition(good == roots.count && shared.streamCount == 1)
for engine in engines { try engine.stop() }
precondition(shared.streamCount == 0)
if !restored {
    for root in roots { try bytes.write(to: root.appendingPathComponent("offline")) }
}
