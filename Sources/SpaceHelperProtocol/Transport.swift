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
    private let connection: NSXPCConnection

    package init(_ connection: NSXPCConnection, timeout: Double, completion: @escaping (Result<Value, Error>) -> Void) {
        self.connection = connection
        self.completion = completion
        connection.interruptionHandler = { [weak self] in self?.finish(.failure(ServiceFailure.disconnected)) }
        connection.invalidationHandler = { [weak self] in self?.finish(.failure(ServiceFailure.disconnected)) }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.finish(.failure(ServiceFailure.disconnected))
        }
    }

    package func finish(_ result: Result<Value, Error>) {
        let handler = lock.withLock { defer { completion = nil }; return completion }
        guard let handler else { return }
        connection.invalidate()
        handler(result)
    }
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

    package static func aggregate(_ tree: RestrictedRoot,
                                  completion: @escaping (Result<TreeSize, RestrictedFailure>) -> Void) throws {
        let service = ServiceID.dailyHelper
        let connection = NSXPCConnection(machServiceName: service, options: .privileged)
        connection.setCodeSigningRequirement(try Peers.requirement(for: service))
        connection.remoteObjectInterface = NSXPCInterface(with: DailyAggregateAPI.self)
        let call = Pending<TreeSize>(connection, timeout: 35) {
            completion($0.mapError { $0 as? RestrictedFailure ?? .unavailable })
        }
        connection.resume()
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in
            call.finish(.failure(ServiceFailure.disconnected))
        }) as? DailyAggregateAPI else { call.finish(.failure(ServiceFailure.disconnected)); return }
        proxy.aggregate(tree.inode, device: tree.device, proof: tree.proof, version: ServiceID.version) {
            bytes, files, generation, status in
            guard status == 0, bytes >= 0, files >= 0 else {
                call.finish(.failure(RestrictedFailure(rawValue: status) ?? .unavailable))
                return
            }
            call.finish(.success(TreeSize(bytes: bytes, files: files,
                                          partialGeneration: generation == 0 ? nil : generation)))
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
