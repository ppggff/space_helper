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

#if SPACE_HELPER_DAILY_PRIVILEGED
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
#else
private final class Restricted: NSObject, ServiceEndpoint, RestrictedAPI {
    let queue = DispatchQueue(label: "restricted.lifecycle")
    var interface: NSXPCInterface { NSXPCInterface(with: RestrictedAPI.self) }
    let sessions: RestrictedSessions

    init(storage: URL, paths: [String]) {
        let hub = SharedFSEvents(roots: paths)
        sessions = RestrictedSessions(storage: storage, sharedEvents: hub) { tree in
            switch SHCheckTrustedRoot(tree.path) {
            case 0: break
            case EFTYPE, ELOOP, EXDEV: throw RestrictedFailure.policy
            case EMFILE, ENFILE: throw RestrictedFailure.unavailable
            default: throw RestrictedFailure.unreadable
            }
            return tree.path
        }
    }

    func measureStatus(_ raw: Int, version: Int, reply: @escaping (Int64, Int64, Int) -> Void) {
        queue.async { [self] in
            switch sessions.measurement(raw, version: version) {
            case .success(let size): reply(size.bytes, size.files, 0)
            case .failure(let reason): reply(0, 0, reason.rawValue)
            }
        }
    }

    func tick() {
        if sessions.canExit() { exit(0) }
    }

    func shutdown() { sessions.shutdown() }

}
#endif

do {
    guard getuid() == 0, geteuid() == 0, getppid() == 1, CommandLine.arguments.count == 1 else {
        throw ServiceFailure.invalid
    }
    umask(0o077)
    let device = try trusted("/").st_dev
    for parent in ["/private", "/private/var", "/private/var/db"] {
        guard try trusted(parent).st_dev == device else { throw ServiceFailure.invalid }
    }
    #if !SPACE_HELPER_DAILY_PRIVILEGED
    var paths: [String] = []
    for tree in SystemTree.allCases {
        let owner = tree.serviceOwner
        if let owner {
            guard owner.uid != 0, owner.name.hasPrefix("_"),
                  getpwnam(owner.name)?.pointee.pw_uid == owner.uid else { continue }
        }
        guard SHRegisterTrustedTree(tree.path, owner?.uid ?? 0, owner?.components ?? 0) == 0 else {
            throw ServiceFailure.invalid
        }
        paths.append(tree.path)
    }
    #endif
    SHRequireTrustedDirectories(device)
    #if SPACE_HELPER_DAILY_PRIVILEGED
    let (service, peer) = (ServiceID.dailyHelper, ServiceID.dailyIndexer)
    #else
    let (service, peer) = (ServiceID.helper, ServiceID.monitor)
    #endif
    let storage = try privateDirectory(URL(fileURLWithPath: "/private/var/db/" + service))
    guard try trusted(storage.path).st_dev == device else { throw ServiceFailure.invalid }
    #if SPACE_HELPER_DAILY_PRIVILEGED
    try runService(DailyRestricted(storage: storage), name: service, peer: peer)
    #else
    try runService(Restricted(storage: storage, paths: paths), name: service, peer: peer)
    #endif
} catch { exit(1) }
