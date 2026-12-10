import CryptoKit
import Darwin
import Foundation

public struct LiveDiagnosticsRequest: Codable, Sendable {
    public let op: String
    public let enabled: Bool?

    public init(op: String, enabled: Bool? = nil) {
        self.op = op
        self.enabled = enabled
    }
}

public enum LiveDiagnostics {
    public static var defaultSettingsURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SpaceHelper", isDirectory: true)
            .appendingPathComponent("settings.json")
    }

    public static func endpoint(for settingsURL: URL) throws -> URL {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &path, path.count)
        guard length > 1, length <= path.count else {
            throw SocketFailure("Could not locate the user's temporary directory")
        }
        let userDirectory = String(decoding: path.prefix(length - 1).map(UInt8.init(bitPattern:)), as: UTF8.self)
        let key = settingsURL.resolvingSymlinksInPath().path
        let scope = SHA256.hash(data: Data(key.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return URL(fileURLWithPath: userDirectory, isDirectory: true)
            .appendingPathComponent("sh-live", isDirectory: true)
            .appendingPathComponent(scope + ".sock")
    }

    public static func request(_ request: LiveDiagnosticsRequest, at endpoint: URL) throws -> Data {
        try LocalSocket.checkDirectory(endpoint.deletingLastPathComponent())
        var address = try LocalSocket.address(endpoint)
        let fd = try LocalSocket.open()
        defer { close(fd) }
        try LocalSocket.connect(fd, to: &address)
        guard LocalSocket.isCurrentUser(fd) else { throw SocketFailure("Unexpected diagnostics peer") }
        try LocalSocket.configure(fd)
        try LocalSocket.write(JSONEncoder().encode(request), to: fd)
        return try LocalSocket.read(from: fd)
    }

    public static func runCommand(_ arguments: [String]) throws {
        let command: LiveDiagnosticsRequest
        switch arguments {
        case ["status"]:
            command = LiveDiagnosticsRequest(op: "status")
        case ["recording", "on"], ["recording", "off"]:
            command = LiveDiagnosticsRequest(op: "setRecording", enabled: arguments[1] == "on")
        default:
            throw SocketFailure("Usage: live-diagnostics status | recording on | recording off")
        }
        let reply = try request(command, at: endpoint(for: defaultSettingsURL))
        let decoded = try JSONSerialization.jsonObject(with: reply)
        guard let object = decoded as? [String: Any], object["ok"] as? Bool == true else {
            throw SocketFailure((decoded as? [String: Any])?["error"] as? String ?? "Invalid diagnostics response")
        }
        let formatted = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        print(String(decoding: formatted, as: UTF8.self))
    }
}

/// Accepts one bounded JSON line per connection. The listener queue owns the
/// descriptors so shutdown cannot accidentally affect a descriptor reused by
/// another subsystem.
public final class LiveDiagnosticsServer: @unchecked Sendable {
    private let endpoint: URL
    private let handle: @MainActor @Sendable (Data) -> Data
    private let listener = DispatchQueue(label: "space-helper.live-diagnostics")
    private let workers = DispatchQueue(label: "space-helper.live-diagnostics.io", attributes: .concurrent)
    private var source: DispatchSourceRead?
    private var owner: Int32 = -1
    private var clients = Set<Int32>()

    public init(endpoint: URL, handle: @escaping @MainActor @Sendable (Data) -> Data) {
        self.endpoint = endpoint
        self.handle = handle
    }

    public func start() throws {
        try listener.sync {
            guard source == nil else { return }
            let directory = endpoint.deletingLastPathComponent()
            if mkdir(directory.path, 0o700) != 0 && errno != EEXIST {
                throw SocketFailure("Could not create diagnostics socket directory", code: errno)
            }
            try LocalSocket.checkDirectory(directory)
            let lock = try LocalSocket.lock(endpoint.appendingPathExtension("lock"))
            do {
                let fd = try LocalSocket.listen(at: endpoint)
                let stream = DispatchSource.makeReadSource(fileDescriptor: fd, queue: listener)
                stream.setEventHandler { [weak self] in self?.acceptClients(on: fd) }
                stream.setCancelHandler { close(fd) }
                owner = lock
                source = stream
                stream.activate()
            } catch {
                close(lock)
                throw error
            }
        }
    }

    public func stop() {
        listener.sync { stopListener() }
    }

    deinit { stopListener() }

    private func stopListener() {
        guard let source else { return }
        self.source = nil
        source.cancel()
        unlink(endpoint.path)
        close(owner)
        owner = -1
        for fd in clients { shutdown(fd, SHUT_RDWR) }
    }

    private func acceptClients(on socket: Int32) {
        guard source?.handle == UInt(socket) else { return }
        for _ in 0..<8 {
            let fd = accept(socket, nil, nil)
            guard fd >= 0 else { return }
            guard clients.count < 4, LocalSocket.isCurrentUser(fd), (try? LocalSocket.configure(fd)) != nil else {
                close(fd)
                continue
            }
            clients.insert(fd)
            workers.async {
                guard let request = try? LocalSocket.read(from: fd, limit: 4_096) else {
                    self.finish(fd)
                    return
                }
                Task {
                    let response = await self.handle(request)
                    self.workers.async {
                        try? LocalSocket.write(response, to: fd)
                        self.finish(fd)
                    }
                }
            }
        }
    }

    private func finish(_ fd: Int32) {
        listener.async {
            self.clients.remove(fd)
            close(fd)
        }
    }
}

private struct SocketFailure: LocalizedError {
    let message: String
    let code: Int32?

    init(_ message: String, code: Int32? = nil) {
        self.message = message
        self.code = code
    }

    var errorDescription: String? {
        guard let code else { return message }
        return "\(message) (\(String(cString: strerror(code))))"
    }
}

private enum LocalSocket {
    static func address(_ endpoint: URL) throws -> sockaddr_un {
        var address = sockaddr_un()
        let path = Array(endpoint.path.utf8CString)
        guard path.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw SocketFailure("Diagnostics socket path is too long")
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.map(UInt8.init(bitPattern:))) }
        return address
    }

    static func withAddress(_ address: inout sockaddr_un, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        let length = socklen_t(address.sun_len)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, length) }
        }
    }

    static func open() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketFailure("Could not create diagnostics socket", code: errno) }
        return fd
    }

    static func connect(_ fd: Int32, to address: inout sockaddr_un) throws {
        let message = "Could not connect to the running app. Check 「设置 → 诊断 → 允许本机诊断连接」"
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw SocketFailure(message, code: errno) }
        if withAddress(&address, { Darwin.connect(fd, $0, $1) }) == 0 { return }
        guard errno == EINPROGRESS else { throw SocketFailure(message, code: errno) }
        var event = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let ready = poll(&event, 1, 2_000)
        guard ready > 0 else { throw SocketFailure(message, code: ready == 0 ? ETIMEDOUT : errno) }
        var failure: Int32 = 0
        var length = socklen_t(MemoryLayout.size(ofValue: failure))
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &failure, &length) == 0 else {
            throw SocketFailure(message, code: errno)
        }
        guard failure == 0 else { throw SocketFailure(message, code: failure) }
    }

    static func checkDirectory(_ directory: URL) throws {
        var info = stat()
        guard lstat(directory.path, &info) == 0 else {
            throw SocketFailure("Diagnostics socket directory is unavailable", code: errno)
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            throw SocketFailure("Diagnostics socket directory must be private to the current user")
        }
    }

    static func lock(_ url: URL) throws -> Int32 {
        let fd = Darwin.open(url.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SocketFailure("Could not open diagnostics socket lock", code: errno) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw SocketFailure("Diagnostics endpoint is already owned or its lock is invalid")
        }
        return fd
    }

    static func listen(at endpoint: URL) throws -> Int32 {
        var address = try address(endpoint)
        var info = stat()
        if lstat(endpoint.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid(), unlink(endpoint.path) == 0 else {
                throw SocketFailure("Diagnostics endpoint is occupied by another file")
            }
        } else if errno != ENOENT {
            throw SocketFailure("Could not inspect diagnostics socket path", code: errno)
        }
        let fd = try open()
        var bound = false
        do {
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
                  withAddress(&address, { bind(fd, $0, $1) }) == 0 else {
                throw SocketFailure("Could not bind diagnostics socket", code: errno)
            }
            bound = true
            guard chmod(endpoint.path, 0o600) == 0, Darwin.listen(fd, 8) == 0 else {
                throw SocketFailure("Could not start diagnostics listener", code: errno)
            }
            return fd
        } catch {
            close(fd)
            if bound { unlink(endpoint.path) }
            throw error
        }
    }

    static func isCurrentUser(_ fd: Int32) -> Bool {
        var user: uid_t = 0
        var group: gid_t = 0
        return getpeereid(fd, &user, &group) == 0 && user == geteuid()
    }

    static func configure(_ fd: Int32) throws {
        var enabled: Int32 = 1
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, 0) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled))) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0 else {
            throw SocketFailure("Could not configure diagnostics socket", code: errno)
        }
    }

    static func read(from fd: Int32, limit: Int = 1_048_576) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: 4_096)
        var result = Data()
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while result.count <= limit, ProcessInfo.processInfo.systemUptime < deadline {
            let count = recv(fd, &bytes, min(bytes.count, limit - result.count + 1), 0)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else {
                throw SocketFailure("Diagnostics connection ended before the response", code: count < 0 ? errno : nil)
            }
            let portion = bytes.prefix(count)
            if let newline = portion.firstIndex(of: 0x0A) {
                result.append(contentsOf: portion.prefix(upTo: newline))
                return result
            }
            result.append(contentsOf: portion)
        }
        throw SocketFailure("Diagnostics message did not finish within the size and time limits")
    }

    static func write(_ message: Data, to fd: Int32) throws {
        var frame = message
        frame.append(0x0A)
        try frame.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let count = send(fd, base.advanced(by: offset), bytes.count - offset, 0)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw SocketFailure("Could not send diagnostics message", code: errno) }
                offset += count
            }
        }
    }
}
