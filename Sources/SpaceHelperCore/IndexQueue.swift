import Foundation

/// The serial queue that owns the index, with a way in for presentation reads.
///
/// Work has the index to itself by default. `readable` admits reads while the
/// work only reads as well, and `pause` admits them between two complete
/// changes. Reads run one at a time, so they may update caches of their own.
final class IndexQueue: @unchecked Sendable {
    private let queue: DispatchQueue
    private let condition = NSCondition()
    private let readTurn = NSLock()
    private var working = false
    private var admittedReads = 0
    private var waitingReads = 0
    private var opportunities: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var openings: UInt64 = 0
    // Only used by the running work.
    private var resumed: UInt64 = 0
    private var nextPause: UInt64 = 0
    private static let minimumWork: UInt64 = 5_000_000

    init(label: String, qos: DispatchQoS) {
        queue = DispatchQueue(label: label, qos: qos)
    }

    func async(execute work: @escaping () -> Void) {
        queue.async { self.exclusively(work) }
    }

    func asyncAfter(deadline: DispatchTime, execute work: @escaping () -> Void) {
        queue.asyncAfter(deadline: deadline) { self.exclusively(work) }
    }

    func sync<T>(execute work: () throws -> T) rethrows -> T {
        try queue.sync { try exclusively(work) }
    }

    /// Runs `body` without waiting for the work already queued.
    func read<T>(_ body: () throws -> T) rethrows -> T {
        condition.lock()
        if working {
            let opening = openings
            waitingReads += 1
            condition.unlock()
            // The condition does not lend this thread's priority to the work it
            // waits for. Queued work of the same class does.
            let priority = DispatchQoS(qosClass: DispatchQoS.QoSClass(rawValue: qos_class_self()) ?? .default, relativePriority: 0)
            queue.async(qos: priority, flags: .enforceQoS) {}
            condition.lock()
            while openings == opening { condition.wait() }
        } else {
            admittedReads += 1
        }
        condition.unlock()
        defer {
            condition.lock()
            admittedReads -= 1
            if admittedReads == 0 { condition.broadcast() }
            let ready = takeOpportunitiesLocked()
            condition.unlock()
            for waiter in ready { waiter.resume() }
        }
        return try readTurn.withLock(body)
    }

    /// Only call from work on this queue. Until `body` returns, neither the
    /// index nor the state of its controller may change.
    func readable<T>(_ body: () throws -> T) rethrows -> T {
        open()
        defer { close() }
        return try body()
    }

    /// The reader count is captured while closing the admission gate.
    /// Elapsed time alone cannot distinguish a reader from a descheduled writer.
    func readableCountingDrain<T>(_ body: () -> T) -> (value: T, readers: Int) {
        open()
        let value = body()
        return (value, close())
    }

    var hasWaitingReads: Bool { condition.withLock { waitingReads > 0 || !opportunities.isEmpty } }

    /// Do not reserve shared memory or an interactive worker behind a busy
    /// volume. This is only a readiness signal, not a lock across an await.
    /// Actual reads still use read(), which revalidates writer exclusion.
    func waitForReadOpportunity() async throws {
        guard condition.withLock({ working || admittedReads > 0 }) else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { token in
                let wait = condition.withLock {
                    guard !Task.isCancelled, working || admittedReads > 0 else { return false }
                    opportunities[id] = token
                    return true
                }
                if !wait { token.resume() }
            }
        } onCancel: {
            let token = self.condition.withLock { self.opportunities.removeValue(forKey: id) }
            token?.resume()
        }
        try Task.checkCancellation()
    }

    private func takeOpportunitiesLocked() -> [CheckedContinuation<Void, Never>] {
        guard !opportunities.isEmpty, !working, admittedReads == 0 else { return [] }
        let ready = Array(opportunities.values)
        opportunities.removeAll()
        return ready
    }

    /// Only call from work on this queue, where the index is consistent. The
    /// work gets at least as much time between pauses as the last reads took.
    func pause() {
        guard hasWaitingReads else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        guard now >= nextPause else { return }
        open()
        close()
        nextPause = resumed + max(Self.minimumWork, resumed - now)
    }

    private func exclusively<T>(_ work: () throws -> T) rethrows -> T {
        close()
        nextPause = resumed + Self.minimumWork
        defer { open() }
        return try work()
    }

    /// Reads that arrive from here on wait, so a stream of them can't hold up the work.
    @discardableResult
    private func close() -> Int {
        condition.lock()
        working = true
        let count = admittedReads
        while admittedReads > 0 { condition.wait() }
        condition.unlock()
        resumed = DispatchTime.now().uptimeNanoseconds
        return count
    }

    /// Every waiting read is admitted, even if the next work closes at once.
    private func open() {
        condition.lock()
        working = false
        if waitingReads > 0 {
            admittedReads += waitingReads
            waitingReads = 0
            openings &+= 1
            condition.broadcast()
        }
        let ready = takeOpportunitiesLocked()
        condition.unlock()
        for waiter in ready { waiter.resume() }
    }
}
