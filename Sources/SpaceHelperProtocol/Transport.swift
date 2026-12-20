import Foundation
import CryptoKit
import Security

package enum ServiceFailure: Error, LocalizedError {
    case unsigned, disconnected, incompatible, invalid, busy

    package var errorDescription: String? {
        switch self {
        case .unsigned: "需要使用同一证书签名的客户端和服务"
        case .disconnected: "后台服务无响应，请检查系统设置中的后台项目"
        case .incompatible: "服务协议不兼容，请更新后台服务"
        case .invalid: "请求无效或目录不在允许的范围内"
        case .busy: "此数据目录已有监控进程"
        }
    }
}

package enum Peers {
    // Pin to the certificate of the running executable, never to a label
    // supplied by the connecting process. Ad-hoc signatures fail closed.
    private static let signingHash = Result<String, Error> {
        var code: SecCode?
        var info: CFDictionary?
        var executable: SecStaticCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &executable) == errSecSuccess, let executable,
              SecCodeCopySigningInformation(executable, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let certificates = (info as? [String: Any])?[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leaf = certificates.first else { throw ServiceFailure.unsigned }
        let digest = Insecure.SHA1.hash(data: SecCertificateCopyData(leaf) as Data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    package static func requirement(for identifier: String) throws -> String {
        let hex = try signingHash.get()
        return "identifier \"\(identifier)\" and certificate leaf = H\"\(hex)\""
    }
}

package final class Pending<Value> {
    private let lock = NSLock()
    private var completion: ((Result<Value, Error>) -> Void)?
    private var timer: DispatchWorkItem?

    package init(completion: @escaping (Result<Value, Error>) -> Void) {
        self.completion = completion
    }

    package convenience init(_ connection: NSXPCConnection, timeout: Double,
                             completion: @escaping (Result<Value, Error>) -> Void) {
        self.init { result in
            connection.invalidate()
            completion(result)
        }
        connection.interruptionHandler = { [weak self] in self?.finish(.failure(ServiceFailure.disconnected)) }
        connection.invalidationHandler = { [weak self] in self?.finish(.failure(ServiceFailure.disconnected)) }
        startTimeout(timeout)
    }

    fileprivate func startTimeout(_ timeout: Double, onTimeout: (() -> Void)? = nil) {
        let timer = DispatchWorkItem { [weak self] in
            if self?.finish(.failure(ServiceFailure.disconnected)) == true { onTimeout?() }
        }
        lock.withLock {
            guard completion != nil else { return }
            self.timer = timer
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        }
    }

    @discardableResult
    package func finish(_ result: Result<Value, Error>) -> Bool {
        let handler = lock.withLock {
            timer?.cancel()
            timer = nil
            defer { completion = nil }
            return completion
        }
        guard let handler else { return false }
        handler(result)
        return true
    }
}

/// Multiplex independent requests on a verified connection. A broken connection
/// fails its own calls once; launchd may supply a replacement on a later call.
package final class SharedXPC: @unchecked Sendable {
    private final class Link {
        let id = UUID()
        let connection: NSXPCConnection
        var calls: [UUID: () -> Void] = [:]
        init(_ connection: NSXPCConnection) { self.connection = connection }
    }

    private let lock = NSLock()
    private let makeConnection: () throws -> NSXPCConnection
    private var link: Link?
    private var retryAt = DispatchTime(uptimeNanoseconds: 0)
    private var retryDelay = 0.25

    package init(makeConnection: @escaping () throws -> NSXPCConnection) {
        self.makeConnection = makeConnection
    }

    package convenience init(service: String, options: NSXPCConnection.Options = [],
                             interface: @escaping () -> NSXPCInterface) {
        self.init {
            let requirement = try Peers.requirement(for: service)
            let connection = NSXPCConnection(machServiceName: service, options: options)
            connection.setCodeSigningRequirement(requirement)
            connection.remoteObjectInterface = interface()
            return connection
        }
    }

    package func send<Value>(timeout: Double, resetOnTimeout: Bool = false, completion: @escaping (Result<Value, Error>) -> Void,
                             perform: (NSXPCConnection, Pending<Value>, @escaping () -> Void,
                                       @escaping () -> Void) -> Void) throws {
        let (link, pending) = try lock.withLock {
            let link = try activeLink()
            let id = UUID()
            let generation = link.id
            let pending = Pending<Value> { [weak self] result in
                self?.removeCall(id, from: generation)
                completion(result)
            }
            link.calls[id] = { pending.finish(.failure(ServiceFailure.disconnected)) }
            return (link, pending)
        }
        let generation = link.id
        pending.startTimeout(timeout, onTimeout: resetOnTimeout ? { [weak self] in self?.disconnect(generation) } : nil)
        perform(link.connection, pending, { [weak self] in self?.receivedReply(from: generation) },
                { [weak self] in self?.disconnect(generation) })
    }

    private func activeLink() throws -> Link {
        if let link { return link }
        guard DispatchTime.now() >= retryAt else { throw ServiceFailure.disconnected }
        let link = Link(try makeConnection())
        let generation = link.id
        link.connection.interruptionHandler = { [weak self] in self?.disconnect(generation) }
        link.connection.invalidationHandler = { [weak self] in self?.disconnect(generation) }
        self.link = link
        link.connection.resume()
        return link
    }

    private func removeCall(_ id: UUID, from generation: UUID) {
        lock.withLock {
            guard let link, link.id == generation else { return }
            link.calls[id] = nil
        }
    }

    private func receivedReply(from generation: UUID) {
        lock.withLock {
            guard link?.id == generation else { return }
            retryDelay = 0.25
        }
    }

    private func disconnect(_ generation: UUID) {
        let ended = lock.withLock { () -> Link? in
            guard let link, link.id == generation else { return nil }
            self.link = nil
            retryAt = .now() + retryDelay
            retryDelay = min(5, retryDelay * 2)
            return link
        }
        guard let ended else { return }
        ended.connection.invalidate()
        for fail in ended.calls.values { fail() }
    }

    deinit { if let generation = link?.id { disconnect(generation) } }
}

package enum Remote {
    // Reopen on every query so a newly installed client can attach to a live
    // engine, and an interrupted service can be relaunched by launchd.
    package static func perform(_ request: Request) async throws -> Report {
        let data = try JSONEncoder().encode(request)
        let connection = NSXPCConnection(machServiceName: ServiceID.monitor)
        connection.setCodeSigningRequirement(try Peers.requirement(for: ServiceID.monitor))
        connection.remoteObjectInterface = NSXPCInterface(with: MonitorAPI.self)
        return try await withCheckedThrowingContinuation { continuation in
            let call = Pending<Report>(connection, timeout: request.action == .read ? 8 : 180) {
                continuation.resume(with: $0)
            }
            connection.resume()
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in
                call.finish(.failure(ServiceFailure.disconnected))
            }) as? MonitorAPI else { call.finish(.failure(ServiceFailure.disconnected)); return }
            proxy.perform(data) { response in
                guard let result = try? JSONDecoder().decode(Report.self, from: response),
                      result.version == ServiceID.version else { call.finish(.failure(ServiceFailure.incompatible)); return }
                call.finish(.success(result))
            }
        }
    }

    private static let aggregateConnection = SharedXPC(service: ServiceID.dailyHelper, options: .privileged) {
        NSXPCInterface(with: DailyAggregateAPI.self)
    }

    package static func aggregate(_ tree: RestrictedRoot,
                                  completion: @escaping (Result<TreeSize, RestrictedFailure>) -> Void) throws {
        try aggregateConnection.send(timeout: 35, resetOnTimeout: true, completion: { (result: Result<TreeSize, Error>) in
            completion(result.mapError { $0 as? RestrictedFailure ?? .unavailable })
        }) { connection, call, receivedReply, lostConnection in
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in lostConnection() }) as? DailyAggregateAPI else {
                lostConnection()
                return
            }
            proxy.aggregate(tree.inode, device: tree.device, proof: tree.proof, version: ServiceID.version) {
                bytes, files, generation, status in
                receivedReply()
                guard status == 0, bytes >= 0, files >= 0 else {
                    call.finish(.failure(RestrictedFailure(rawValue: status) ?? .unavailable))
                    return
                }
                call.finish(.success(TreeSize(bytes: bytes, files: files,
                                              partialGeneration: generation == 0 ? nil : generation)))
            }
        }
    }

    package static func measure(_ tree: SystemTree, daily: Bool = false,
                                completion: @escaping (Result<TreeSize, RestrictedFailure>) -> Void) throws {
        let service = daily ? ServiceID.dailyHelper : ServiceID.helper
        let connection = NSXPCConnection(machServiceName: service, options: .privileged)
        connection.setCodeSigningRequirement(try Peers.requirement(for: service))
        connection.remoteObjectInterface = NSXPCInterface(with: RestrictedAPI.self)
        let call = Pending<TreeSize>(connection, timeout: 30) {
            completion($0.mapError { $0 as? RestrictedFailure ?? .unavailable })
        }
        connection.resume()
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in
            call.finish(.failure(ServiceFailure.disconnected))
        }) as? RestrictedAPI else { call.finish(.failure(ServiceFailure.disconnected)); return }
        proxy.measureStatus(tree.rawValue, version: ServiceID.version) { bytes, files, status in
            guard status == 0, bytes >= 0, files >= 0 else {
                call.finish(.failure(RestrictedFailure(rawValue: status) ?? .unavailable))
                return
            }
            call.finish(.success(TreeSize(bytes: bytes, files: files)))
        }
    }
}
