import Foundation
import SpaceHelperCore
import SpaceHelperProtocol

// Instantiated by the privileged entry point with its fixed policy. Nothing
// coming over XPC can select a storage directory or change the resolver.
package final class RestrictedSessions {
    private let storage: URL
    private let resolve: (SystemTree) throws -> String
    private let sharedEvents: SharedFSEvents?
    private var engines: [SystemTree: MonitoringEngine] = [:]
    private var expires: [SystemTree: DispatchTime] = [:]
    private var lastUse = DispatchTime.now()

    package init(storage: URL, sharedEvents: SharedFSEvents? = nil, resolve: @escaping (SystemTree) throws -> String) {
        self.storage = storage
        self.sharedEvents = sharedEvents
        self.resolve = resolve
    }

    private func remove(_ tree: SystemTree) {
        try? engines.removeValue(forKey: tree)?.stop()
        expires[tree] = nil
    }

    package func measure(_ raw: Int, version: Int) -> TreeSize? {
        try? measurement(raw, version: version).get()
    }

    package func measurement(_ raw: Int, version: Int) -> Result<TreeSize, RestrictedFailure> {
        guard version == ServiceID.version, let tree = SystemTree(rawValue: raw) else { return .failure(.policy) }
        let path: String
        do { path = try resolve(tree) }
        catch {
            remove(tree)
            return .failure(error as? RestrictedFailure ?? .policy)
        }
        do {
            // The live stream deliberately avoids WatchRoot. Recheck the root
            // inode before publishing, even when nothing below it changed.
            if let current = engines[tree], !current.matchesDirectory(path) { remove(tree) }
            let engine = try engines[tree] ?? MonitoringEngine(root: path, storage: storage, sharedEvents: sharedEvents)
            guard engine.root == path else { return .failure(.policy) }
            engines[tree] = engine
            lastUse = .now()
            expires[tree] = lastUse + .seconds(60)
            try engine.maintain()
            guard engine.matchesDirectory(path) else {
                remove(tree)
                return .failure(.catchingUp)
            }
            return engine.restrictedMeasurement()
        } catch { return .failure(.unavailable) }
    }

    package func canExit(now: DispatchTime = .now()) -> Bool {
        for (tree, deadline) in expires where deadline <= now {
            remove(tree)
        }
        return engines.isEmpty && lastUse + .seconds(65) < now
    }

    package func shutdown() {
        for engine in engines.values { try? engine.stop() }
        engines.removeAll()
        expires.removeAll()
    }
}
