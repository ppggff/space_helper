import Foundation

/// One pool for disposable rapid-change windows and analysis outlines across
/// volumes. The returned values are immutable snapshots. Eviction never
/// invalidates a read in progress or a page token issued to a client.
final class QueryResultCache: @unchecked Sendable {
    static let shared = QueryResultCache(budget: .shared)

    final class Slot<Value>: @unchecked Sendable {
        private let pool: QueryResultCache
        private let id = UUID()
        init(in pool: QueryResultCache = .shared) { self.pool = pool }
        deinit { pool.remove(id) }

        var value: Value? { pool.read(id) as? Value }
        var limit: Int { pool.budget.limits.resultBytes }

        @discardableResult
        func store(_ value: Value, cost: Int) -> UUID? {
            pool.insert(value, for: id, cost: cost)
        }

        func clear(ifCurrent token: UUID? = nil) { pool.remove(id, token: token) }
    }

    private struct Entry {
        let token = UUID()
        let value: Any
        let cost: Int
        var accessed: DispatchTime
    }

    private let budget: WorkBudget
    private let lock = NSLock()
    private var entries = [UUID: Entry]()
    private var total = 0
    private let idleLimit: TimeInterval
    private var expirationScheduled = false
    var usage: Int { lock.withLock { total } }

    init(budget: WorkBudget, idleLimit: TimeInterval = 8) {
        self.idleLimit = idleLimit
        self.budget = budget
        budget.observeLimits(self) { pool in
            pool.lock.withLock {
                let limits = pool.budget.limits
                pool.trim(to: limits.resultBytes)
                if limits.expireIdleResults { pool.expireIdle() }
            }
        }
    }

    private func trim(to limit: Int) {
        while total > limit, let oldest = entries.min(by: { $0.value.accessed < $1.value.accessed }) {
            total -= oldest.value.cost
            entries[oldest.key] = nil
        }
    }

    // Use one timer for the entire process. Recheck actual recency and
    // pressure on firing so a refresh or recovery cannot lose a newer entry.
    private func expireIdle() {
        let now = DispatchTime.now()
        for (id, entry) in entries where entry.accessed + idleLimit <= now {
            total -= entry.cost
            entries[id] = nil
        }
        guard !expirationScheduled, let oldest = entries.values.map(\.accessed).min() else { return }
        expirationScheduled = true
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: oldest + idleLimit) { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                self.expirationScheduled = false
                if self.budget.limits.expireIdleResults { self.expireIdle() }
            }
        }
    }

    private func remove(_ id: UUID, token: UUID? = nil) {
        lock.withLock {
            guard token == nil || entries[id]?.token == token else { return }
            total -= entries.removeValue(forKey: id)?.cost ?? 0
        }
    }

    private func read(_ id: UUID) -> Any? {
        lock.withLock {
            entries[id]?.accessed = .now()
            return entries[id]?.value
        }
    }

    private func insert(_ value: Any, for id: UUID, cost: Int) -> UUID? {
        lock.withLock {
            total -= entries.removeValue(forKey: id)?.cost ?? 0
            let limits = budget.limits
            let limit = limits.resultBytes
            let bytes = max(256, cost)
            guard bytes <= limit else { return nil }
            trim(to: limit - bytes)
            let entry = Entry(value: value, cost: bytes, accessed: .now())
            entries[id] = entry
            total += bytes
            if limits.expireIdleResults { expireIdle() }
            return entry.token
        }
    }
}
