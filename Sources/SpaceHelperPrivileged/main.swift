import CSpaceHelper
import Foundation
import SpaceHelperCore
import SpaceHelperEngine
import SpaceHelperProtocol

private func trusted(_ path: String) throws -> stat {
    let fd = open(path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
    guard fd >= 0 else { throw RestrictedFailure.unreadable }
    defer { close(fd) }
    var status = stat()
    guard fstat(fd, &status) == 0, status.st_uid == 0, status.st_mode & 0o022 == 0,
          SHHasNoExtendedACL(fd) != 0 else {
        throw ServiceFailure.invalid
    }
    return status
}

private final class DailyRestricted: NSObject, ServiceEndpoint, DailyAggregateAPI {
    let queue = DispatchQueue(label: "restricted.aggregate")
    var interface: NSXPCInterface { NSXPCInterface(with: DailyAggregateAPI.self) }
    let reader: DailyAggregate

    init(storage: URL) {
        reader = DailyAggregate(storage: storage.path)
        super.init()
        reader.start(on: queue)
    }

    func aggregate(_ inode: UInt64, device: Int32, proof: Data, version: Int,
                   reply: @escaping (Int64, Int64, UInt64, Int) -> Void) {
        guard version == ServiceID.version, proof.count == 32 else {
            reply(0, 0, 0, RestrictedFailure.policy.rawValue)
            return
        }
        let deadline = DispatchTime.now() + .seconds(32)
        queue.async { [self] in
            reader.request(inode: inode, device: device, proof: proof, on: queue, deadline: deadline) { result in
                switch result {
                case .success(let value): reply(value.bytes, value.files, value.partialGeneration ?? 0, 0)
                case .failure(let reason): reply(0, 0, 0, reason.rawValue)
                }
            }
        }
    }

    func tick() { if reader.idle() { exit(0) } }
    func shutdown() { reader.stop() }
}

do {
    guard getuid() == 0, geteuid() == 0, getppid() == 1, CommandLine.arguments.count == 1 else {
        throw ServiceFailure.invalid
    }
    umask(0o077)
    let device = try trusted("/").st_dev
    for parent in ["/private", "/private/var", "/private/var/db"] {
        guard try trusted(parent).st_dev == device else { throw ServiceFailure.invalid }
    }
    // Measurements verify each directory as they open it. Block the unchecked
    // path-based readers this binary also links.
    SHDisablePathReads()
    let service = ServiceID.dailyHelper
    let storage = try privateDirectory(URL(fileURLWithPath: "/private/var/db/" + service))
    guard try trusted(storage.path).st_dev == device else { throw ServiceFailure.invalid }
    try runService(DailyRestricted(storage: storage), name: service, peer: ServiceID.dailyIndexer)
} catch { exit(1) }
