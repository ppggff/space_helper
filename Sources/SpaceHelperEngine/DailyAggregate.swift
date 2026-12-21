import CSpaceHelper
import Darwin
import Foundation
import SpaceHelperCore
import SpaceHelperProtocol

/// Confined to the privileged endpoint's serial queue. The bounded index
/// is process-local. No child identifiers or event paths are returned over XPC.
package final class DailyAggregate {
    private struct Sample {
        let value: TreeSize
        let signature: UInt64
        let missing: UInt64
        let validUntil: TimeInterval
        var lastUse: TimeInterval
        var index: RestrictedFileIndex?
        var changes: RestrictedChanges
    }

    private struct Scan {
        let totals: SHPartialTotals
        let index: RestrictedFileIndex?
        // An incremental read must never postpone the periodic full check.
        let previousExpiry: TimeInterval?
    }

    private struct Patch {
        let index: RestrictedFileIndex
        let files: Set<String>
        let validUntil: TimeInterval
    }
    private var cache = [RestrictedRoot: Sample]()
    private let storage: String
    private let indexLimit: Int
    private static let totalLimit = 262_144
    private(set) var incrementalRefreshes = 0
    private(set) var fullMeasurements = 0
    private var lastSweep: TimeInterval = 0
    private var watcher: FSEventsWatcher?
    private var lastRequest = ProcessInfo.processInfo.systemUptime

    package typealias Reply = (Result<TreeSize, RestrictedFailure>) -> Void
    private final class Job {
        var replies: [Reply] = []
        var changes = RestrictedChanges()
        var reserved = 0
    }
    private var jobs = [RestrictedRoot: Job]()
    private let workers: OperationQueue

    package init(storage: String, workers: OperationQueue = OperationQueue(), indexLimit: Int = 131_072) {
        self.indexLimit = max(0, min(indexLimit, Self.totalLimit))
        self.storage = storage
        self.workers = workers
        workers.qualityOfService = .utility
        workers.maxConcurrentOperationCount = 2
    }

    package func start(on queue: DispatchQueue) {
        let events = FSEventsWatcher(paths: ["/"], latency: 0.5) { [weak self] batch in
            queue.async { self?.invalidate(batch) }
        }
        guard events.start() else { return }
        watcher = events
        // A modification immediately following registration can coalesce
        // with a pre-registration creation. Recheck only small, already
        // measured roots on their next request, once per stream.
        queue.asyncAfter(deadline: .now() + 1) { [weak self, weak events] in
            guard let self, let events, self.watcher === events else { return }
            self.verifyRegistration()
        }
    }

    func verifyRegistration() {
        for root in cache.keys where jobs[root] == nil {
            guard let sample = cache[root], let index = sample.index,
                  index.count <= RestrictedChanges.limit, sample.changes.isEmpty else { continue }
            cache[root]?.changes.requireRebuild()
        }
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
        // Different monitored locations can have overlapping candidates.
        let changed = SharedFSEvents.route(batch, roots: paths, includeAncestors: true)
        for key in cache.keys where jobs[key] == nil {
            guard let events = changed[key.path] else { continue }
            if cache[key]?.index == nil { cache[key]?.changes.requireRebuild() }
            else { cache[key]?.changes.append(events, under: key.path) }
        }
        for (key, job) in jobs {
            if let events = changed[key.path] { job.changes.append(events, under: key.path) }
        }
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
        if lastRequest - lastSweep >= 60 {
            lastSweep = lastRequest
            cache = cache.filter { lastRequest - $0.value.lastUse < 60 }
        }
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
        let patch = takePatch(root)
        job.reserved = patch?.index.count ?? 0
        let limit = watcher == nil ? 0 : indexLimit
        jobs[root] = job
        let operation = BlockOperation { [weak self, weak job] in
            guard let job else { return }
            let result: Result<Scan, RestrictedFailure> = DispatchTime.now() + .seconds(15) < deadline
                ? Self.scan(root, patch: patch, limit: limit) : .failure(.catchingUp)
            owner.async { [weak self] in
                guard let self, self.jobs[root] === job else { return }
                self.jobs[root] = nil
                let value: Result<TreeSize, RestrictedFailure>
                do {
                    value = .success(try self.publish(result, root: root, changes: job.changes))
                } catch { value = .failure(error as? RestrictedFailure ?? .unavailable) }
                job.replies.forEach { $0(value) }
            }
        }
        workers.addOperation(operation)
        owner.asyncAfter(deadline: deadline) { [weak self, weak job, weak operation] in
            guard let self, let job, self.jobs[root] === job else { return }
            self.jobs[root] = nil
            operation?.cancel()
            self.cache[root] = nil
            job.replies.forEach { $0(.failure(.catchingUp)) }
        }
    }

    private func cached(_ root: RestrictedRoot) -> TreeSize? {
        let now = ProcessInfo.processInfo.systemUptime
        guard let sample = cache[root], sample.changes.isEmpty, sample.validUntil > now, watcher != nil else { return nil }
        cache[root]?.lastUse = now
        return sample.value
    }

    private func takePatch(_ root: RestrictedRoot) -> Patch? {
        guard watcher != nil, let sample = cache[root], let index = sample.index else { return nil }
        // Transfer ownership to one job. A timeout or error cannot leave
        // partially updated rows available to the next request.
        cache[root]?.index = nil
        guard !sample.changes.rebuild, !sample.changes.files.isEmpty,
              sample.validUntil > ProcessInfo.processInfo.systemUptime else { return nil }
        return Patch(index: index, files: sample.changes.files, validUntil: sample.validUntil)
    }

    private static func scan(_ root: RestrictedRoot, patch: Patch?, limit: Int) -> Result<Scan, RestrictedFailure> {
        let deadline = clock_gettime_nsec_np(CLOCK_MONOTONIC) + 15_000_000_000
        if let patch, patch.validUntil > ProcessInfo.processInfo.systemUptime,
           let totals = patch.index.refresh(root, files: patch.files, deadline: deadline) {
            return .success(Scan(totals: totals, index: patch.index, previousExpiry: patch.validUntil))
        }
        var totals = SHPartialTotals()
        let index = limit > 0 ? RestrictedFileIndex(limit: limit) : nil
        let code = index?.build(root, totals: &totals, deadline: deadline)
            ?? SHMeasureIndexed(root.path, root.inode, &totals, nil, nil, deadline)
        guard code == 0 else { return .failure(failure(code)) }
        return .success(Scan(totals: totals, index: index?.usable == true ? index : nil, previousExpiry: nil))
    }

    func measure(inode: UInt64, device: Int32, proof: Data) throws -> TreeSize {
        let root = try verifiedRoot(inode: inode, device: device, proof: proof)
        if let value = cached(root) { return value }
        let scan = Self.scan(root, patch: takePatch(root), limit: watcher == nil ? 0 : indexLimit)
        return try publish(scan, root: root, changes: RestrictedChanges())
    }

    private func publish(_ scan: Result<Scan, RestrictedFailure>, root: RestrictedRoot,
                         changes: RestrictedChanges) throws -> TreeSize {
        let now = ProcessInfo.processInfo.systemUptime
        let measured: Scan
        do {
            measured = try scan.get()
            guard try resolve(inode: root.inode, device: root.device, proof: root.proof) == root else {
                throw RestrictedFailure.catchingUp
            }
        } catch {
            cache[root] = nil
            throw error
        }
        let result = measured.totals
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
        if measured.previousExpiry == nil { fullMeasurements += 1 } else { incrementalRefreshes += 1 }
        var index = measured.index
        if let count = index?.count {
            let reserved = jobs.values.reduce(0) { $0 + $1.reserved }
            let existing = cache.values.reduce(0) { $0 + ($1.index?.count ?? 0) }
            if existing + reserved + count > Self.totalLimit { index = nil }
        }
        cache[root] = Sample(value: value, signature: result.signature, missing: result.missing,
                             validUntil: measured.previousExpiry ?? now + 60, lastUse: now,
                             index: index, changes: changes)
        return value
    }
}
