import Foundation

/// Recovery may hold an entire replacement tree. Isolate it from the
/// interactive budget. Do not let one unresponsive disk stop every other
/// disk: after a grace period allow one additional scan. No index lock is
/// held while waiting and each new watcher is already receiving events.
final class RecoveryLane: @unchecked Sendable {
    static let shared = RecoveryLane()
    private let lock = NSLock()
    private var running = 0
    private var queue = [UUID]()

    final class Ticket: @unchecked Sendable {
        private let lane: RecoveryLane
        fileprivate init(_ lane: RecoveryLane) { self.lane = lane }
        deinit { lane.lock.withLock { lane.running -= 1 } }
    }

    func tryStart(_ id: UUID, waited: TimeInterval) -> Ticket? {
        lock.withLock {
            if !queue.contains(id) { queue.append(id) }
            guard queue.first == id, running == 0 || (running == 1 && waited >= 30) else { return nil }
            queue.removeFirst()
            running += 1
            return Ticket(self)
        }
    }

    func cancel(_ id: UUID) {
        lock.withLock { queue.removeAll { $0 == id } }
    }

    func acquire(untilCancelled cancelled: () -> Bool) async throws -> Ticket {
        let id = UUID(), start = ProcessInfo.processInfo.systemUptime
        defer { cancel(id) }
        while !cancelled() {
            if let ticket = tryStart(id, waited: ProcessInfo.processInfo.systemUptime - start) { return ticket }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw ScanError.cancelled
    }
}
