import CSpaceHelper
import Darwin
import Foundation
import SpaceHelperCore
import SpaceHelperProtocol

/// Confined to the privileged endpoint's serial queue. Cached state is
/// volatile, bounded, and contains no child paths or per-directory locks.
package final class DailyAggregate {
    private struct Sample {
        let value: TreeSize
        let signature: UInt64
        let missing: UInt64
        var validUntil: TimeInterval
        var lastUse: TimeInterval
    }
    private var cache = [RestrictedRoot: Sample]()
    private let storage: String
    private var watcher: FSEventsWatcher?
    private var lastRequest = ProcessInfo.processInfo.systemUptime

    package init(storage: String) { self.storage = storage }

    package func start(on queue: DispatchQueue) {
        let events = FSEventsWatcher(paths: ["/"], latency: 0.5) { [weak self] batch in
            queue.async { self?.invalidate(batch) }
        }
        if events.start() { watcher = events }
    }

    package func stop() { watcher?.stop(); watcher = nil; cache.removeAll() }
    package func idle() -> Bool { ProcessInfo.processInfo.systemUptime - lastRequest > 65 }

    func invalidate(_ batch: [FileSystemEvent]) {
        guard !cache.isEmpty else { return }
        let paths = Set(cache.keys.map(\.path))
        let changed = SharedFSEvents.route(batch, roots: paths)
        for key in cache.keys where changed[key.path] != nil { cache[key]?.validUntil = 0 }
    }

    private func resolve(inode: UInt64, device: Int32, proof: Data) throws -> RestrictedRoot {
        guard proof.count == 32 else { throw RestrictedFailure.policy }
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let error = SHStartupDirectory(inode, &buffer, buffer.count)
        guard error == 0 else { throw Self.failure(error) }
        guard let path = String(validatingCString: buffer), path != "/", path.hasPrefix("/"),
              path != StartupLayout.data, PathRules.normalize(path) == path,
              !PathRules.contains(path, under: storage), !PathRules.contains(storage, under: path)
        else { throw RestrictedFailure.policy }
        let root = RestrictedRoot(path: path, inode: inode, device: device)
        var st = stat()
        guard root.proof == proof, lstat(path, &st) == 0, st.st_dev == device, st.st_ino == inode
        else { throw RestrictedFailure.policy }
        return root
    }

    private static func failure(_ error: Int32) -> RestrictedFailure {
        switch error {
        case EACCES, EPERM: return .unreadable
        case ENOENT, ESTALE, ENOTDIR: return .catchingUp
        case EINVAL, EXDEV, ELOOP: return .policy
        default: return .unavailable
        }
    }

    package func measure(inode: UInt64, device: Int32, proof: Data) throws -> TreeSize {
        let now = ProcessInfo.processInfo.systemUptime
        lastRequest = now
        let root: RestrictedRoot
        do { root = try resolve(inode: inode, device: device, proof: proof) }
        catch {
            if let key = cache.keys.first(where: { $0.inode == inode }) { cache[key] = nil }
            throw error
        }
        if let sample = cache[root], sample.validUntil > now, watcher != nil {
            cache[root]?.lastUse = now
            return sample.value
        }
        var result = SHPartialTotals()
        let code = SHMeasureTotals(root.path, root.inode, &result)
        guard code == 0 else { cache[root] = nil; throw Self.failure(code) }
        guard try resolve(inode: inode, device: device, proof: proof) == root else {
            cache[root] = nil
            throw RestrictedFailure.catchingUp
        }
        // A completely unreadable tree is not an observed zero.
        guard result.missing == 0 || result.files > 0 else {
            cache[root] = nil
            throw RestrictedFailure.incomplete
        }
        var generation: UInt64?
        if result.missing > 0 {
            if let old = cache[root], old.missing == result.missing, old.signature == result.signature {
                generation = old.value.partialGeneration
            } else { generation = UInt64.random(in: 1...UInt64.max) }
        }
        let value = TreeSize(bytes: result.bytes, files: result.files, partialGeneration: generation)
        if cache.count >= 1024, cache[root] == nil {
            cache = cache.filter { now - $0.value.lastUse < 60 }
            if cache.count >= 1024, let oldest = cache.min(by: { $0.value.lastUse < $1.value.lastUse }) {
                cache[oldest.key] = nil
            }
        }
        cache[root] = Sample(value: value, signature: result.signature, missing: result.missing,
                             validUntil: now + 60, lastUse: now)
        return value
    }
}
