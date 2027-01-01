import Foundation
import SpaceHelperProtocol
import SystemConfiguration

package protocol ServiceEndpoint: NSObjectProtocol {
    var queue: DispatchQueue { get }
    var interface: NSXPCInterface { get }
    func tick()
    func shutdown()
}

private final class ListenerDelegate: NSObject, NSXPCListenerDelegate {
    let service: ServiceEndpoint
    let peer: String

    init(_ service: ServiceEndpoint, peer: String) {
        self.service = service
        self.peer = peer
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        var allowedUser = geteuid()
        if allowedUser == 0 {
            guard SCDynamicStoreCopyConsoleUser(nil, &allowedUser, nil) != nil, allowedUser != 0 else { return false }
        }
        guard connection.effectiveUserIdentifier == allowedUser else { return false }
        connection.setCodeSigningRequirement(peer)
        connection.exportedInterface = service.interface
        connection.exportedObject = service
        connection.resume()
        return true
    }
}

package func runService(_ service: ServiceEndpoint, name: String, peer: String) throws -> Never {
    let listener = NSXPCListener(machServiceName: name)
    let requirement = try Peers.requirement(for: peer)
    let delegate = ListenerDelegate(service, peer: requirement)
    listener.setConnectionCodeSigningRequirement(requirement)
    listener.delegate = delegate
    signal(SIGTERM, SIG_IGN)
    let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: service.queue)
    termination.setEventHandler {
        listener.invalidate()
        service.shutdown()
        exit(0)
    }
    termination.resume()
    let timer = DispatchSource.makeTimerSource(queue: service.queue)
    timer.schedule(deadline: .now(), repeating: 2, leeway: .milliseconds(250))
    timer.setEventHandler { service.tick() }
    timer.resume()
    listener.resume()
    withExtendedLifetime((delegate, timer, termination, listener)) { dispatchMain() }
}

package func privateDirectory(_ url: URL) throws -> URL {
    let path = url.path
    guard mkdir(path, 0o700) == 0 || errno == EEXIST else { throw POSIXError(.EACCES) }
    let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
    guard fd >= 0 else { throw ServiceFailure.invalid }
    defer { close(fd) }
    var st = stat()
    guard fstat(fd, &st) == 0, st.st_uid == geteuid(), st.st_mode & 0o077 == 0 else {
        throw ServiceFailure.invalid
    }
    return url
}
