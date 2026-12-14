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

    package typealias Reply = (Result<TreeSize, RestrictedFailure>) -> Void
    private final class Job {
        var replies: [Reply] = []
        var invalidated = false
    }
    private var jobs = [RestrictedRoot: Job]()
    private let workers: OperationQueue

    package init(storage: String, workers: OperationQueue = OperationQueue()) {
        self.storage = storage
        self.workers = workers
        workers.qualityOfService = .utility
        workers.maxConcurrentOperationCount = 2
    }

    package func start(on queue: DispatchQueue) {
        let events = FSEventsWatcher(paths: ["/"], latency: 0.5) { [weak self] batch in
            queue.async { self?.invalidate(batch) }
        }
        if events.start() { watcher = events }
    }

    package func stop() {
        watcher?.stop()
        watcher = nil
        workers.cancelAllOperations()
        cache.removeAll()
        let pending = jobs
        jobs.removeAll()
        for job in pending.values { job.replies.forEach { $0(.failure(.unavailable)) } }
    }
    package func idle() -> Bool { jobs.isEmpty && ProcessInfo.processInfo.systemUptime - lastRequest > 65 }

    func invalidate(_ batch: [FileSystemEvent]) {
        guard !cache.isEmpty || !jobs.isEmpty else { return }
        let paths = Set(cache.keys.map(\.path)).union(jobs.keys.map(\.path))
        let changed = SharedFSEvents.route(batch, roots: paths)
        for key in cache.keys where changed[key.path] != nil { cache[key]?.validUntil = 0 }
        for (key, job) in jobs where changed[key.path] != nil { job.invalidated = true }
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

    private func verifiedRoot(inode: UInt64, device: Int32, proof: Data) throws -> RestrictedRoot {
        lastRequest = ProcessInfo.processInfo.systemUptime
        do { return try resolve(inode: inode, device: device, proof: proof) }
        catch {
            if let key = cache.keys.first(where: { $0.inode == inode }) { cache[key] = nil }
            throw error
        }
    }

    // Only the descriptor walk runs off the owner queue. Reserve its full
    // 15-second budget and leave time to reply before the client's timeout.
    package func request(inode: UInt64, device: Int32, proof: Data, on owner: DispatchQueue,
                         deadline: DispatchTime, reply: @escaping Reply) {
        dispatchPrecondition(condition: .onQueue(owner))
        let root: RestrictedRoot
        do { root = try verifiedRoot(inode: inode, device: device, proof: proof) }
        catch { reply(.failure(error as? RestrictedFailure ?? .unavailable)); return }
        if let value = cached(root) { reply(.success(value)); return }
        if let job = jobs[root] {
            guard job.replies.count < 24 else { reply(.failure(.catchingUp)); return }
            job.replies.append(reply)
            return
        }
        guard jobs.count < 48, DispatchTime.now() + .seconds(15) < deadline else {
            reply(.failure(.catchingUp))
            return
        }
        let job = Job()
        job.replies = [reply]
        jobs[root] = job
        let operation = BlockOperation { [weak self, weak job] in
            guard let job else { return }
            let result: Result<SHPartialTotals, RestrictedFailure> = DispatchTime.now() + .seconds(15) < deadline
                ? Self.scan(root) : .failure(.catchingUp)
            owner.async { [weak self] in
                guard let self, self.jobs[root] === job else { return }
                self.jobs[root] = nil
                let value: Result<TreeSize, RestrictedFailure>
                do {
                    let size = try self.publish(result, root: root)
                    if job.invalidated { self.cache[root]?.validUntil = 0 }
                    value = .success(size)
                } catch { value = .failure(error as? RestrictedFailure ?? .unavailable) }
                job.replies.forEach { $0(value) }
            }
        }
        workers.addOperation(operation)
        owner.asyncAfter(deadline: deadline) { [weak self, weak job, weak operation] in
            guard let self, let job, self.jobs[root] === job else { return }
            self.jobs[root] = nil
            operation?.cancel()
            job.replies.forEach { $0(.failure(.catchingUp)) }
        }
    }

    private func cached(_ root: RestrictedRoot) -> TreeSize? {
        let now = ProcessInfo.processInfo.systemUptime
        guard let sample = cache[root], sample.validUntil > now, watcher != nil else { return nil }
        cache[root]?.lastUse = now
        return sample.value
    }

    private static func scan(_ root: RestrictedRoot) -> Result<SHPartialTotals, RestrictedFailure> {
        var result = SHPartialTotals()
        let code = SHMeasureTotals(root.path, root.inode, &result)
        return code == 0 ? .success(result) : .failure(failure(code))
    }

    func measure(inode: UInt64, device: Int32, proof: Data) throws -> TreeSize {
        let root = try verifiedRoot(inode: inode, device: device, proof: proof)
        if let value = cached(root) { return value }
        return try publish(Self.scan(root), root: root)
    }

    private func publish(_ scan: Result<SHPartialTotals, RestrictedFailure>, root: RestrictedRoot) throws -> TreeSize {
        let now = ProcessInfo.processInfo.systemUptime
        let result: SHPartialTotals
        do {
            result = try scan.get()
            guard try resolve(inode: root.inode, device: root.device, proof: root.proof) == root else {
                throw RestrictedFailure.catchingUp
            }
        } catch {
            cache[root] = nil
            throw error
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
