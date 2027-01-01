import Foundation
import SpaceHelperProtocol

/// One owner retains these slots across page changes. A cancelled underlying
/// read still occupies its volume's slot until it actually returns.
@MainActor final class DiskReadSlots {
    private var active: [String: Int] = [:]
    private let maximumWait: Duration?

    init(maximumWait: Duration? = nil) { self.maximumWait = maximumWait }

    func start(_ key: String) -> Bool {
        guard active[key, default: 0] < 4 else { return false }
        active[key, default: 0] += 1
        return true
    }

    func end(_ key: String) {
        if active[key] == 1 { active[key] = nil }
        else { active[key, default: 0] -= 1 }
    }

    func window(_ duration: Duration) -> DiskReadWindow {
        let deadline = ContinuousClock.now.advanced(by: min(duration, maximumWait ?? duration))
        return DiskReadWindow(slots: self, deadline: min(deadline, DiskReadWindow.outerDeadline ?? deadline))
    }
}

/// Reuse the same absolute deadline for every dependent step. A timeline
/// selection can further restrict nested queries, including owner discovery.
@MainActor struct DiskReadWindow {
    @TaskLocal static var outerDeadline: ContinuousClock.Instant?
    let slots: DiskReadSlots
    let deadline: ContinuousClock.Instant

    func read<Input, Value: Sendable>(_ inputs: [Input], key: (Input) -> String,
                                      missing: (@MainActor () -> Value)? = nil,
                                      operation: @escaping @MainActor (Input) async throws -> Value) async throws -> [Value] {
        try await DiskReadBatch<Value>.read(inputs, window: self, key: key, missing: missing, operation: operation)
    }

    func one<Value: Sendable>(_ key: String, _ operation: @escaping @MainActor () async throws -> Value) async throws -> Value {
        try await read([key], key: { $0 }) { _ in try await operation() }[0]
    }
}

/// A structured group must wait for even a non-cooperative reader. Only the
/// continuation can publish results, never a late worker. Partial results
/// are opt-in and preserve the input positions even on error or saturation.
@MainActor final class DiskReadBatch<Value: Sendable> {
    private var waiting: CheckedContinuation<[Value], Error>?
    private var workers = [Task<Void, Never>]()
    private var timer: Task<Void, Never>?
    private var values: [Int: Value] = [:]

    static func read<Input>(_ inputs: [Input], slots: DiskReadSlots, key: (Input) -> String,
                            timeout: Duration, missing: (@MainActor () -> Value)? = nil,
                            operation: @escaping @MainActor (Input) async throws -> Value) async throws -> [Value] {
        try await read(inputs, window: slots.window(timeout), key: key, missing: missing, operation: operation)
    }

    static func read<Input>(_ inputs: [Input], window: DiskReadWindow, key: (Input) -> String,
                            missing: (@MainActor () -> Value)?,
                            operation: @escaping @MainActor (Input) async throws -> Value) async throws -> [Value] {
        try Task.checkCancellation()
        guard !inputs.isEmpty else { return [] }
        let batch = DiskReadBatch()
        let count = inputs.count
        // Several mount points can share a containing volume. Group their
        // lookups rather than consuming all its slots within one request.
        let groups = Dictionary(grouping: inputs.enumerated().map { ($0.offset, $0.element) }, by: { key($0.1) })
        let result = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                batch.waiting = continuation
                guard ContinuousClock.now < window.deadline else {
                    batch.expire(count, missing)
                    return
                }
                for (id, group) in groups {
                    guard window.slots.start(id) else {
                        guard let missing else { batch.finish(.failure(ServiceFailure.busy)); return }
                        for (index, _) in group { batch.values.updateValue(missing(), forKey: index) }
                        continue
                    }
                    batch.workers.append(Task { @MainActor [weak batch] in
                        defer { window.slots.end(id) }
                        for (index, input) in group {
                            guard !Task.isCancelled, batch?.waiting != nil else { return }
                            guard ContinuousClock.now < window.deadline else { batch?.expire(count, missing); return }
                            let value: Value
                            do { value = try await operation(input) }
                            catch {
                                guard let missing else { batch?.finish(.failure(error)); return }
                                value = missing()
                            }
                            guard let batch, batch.waiting != nil else { return }
                            guard ContinuousClock.now < window.deadline else { batch.expire(count, missing); return }
                            batch.values.updateValue(value, forKey: index)
                            batch.completeIfReady(count)
                        }
                    })
                }
                batch.completeIfReady(count)
                guard batch.waiting != nil else { return }
                batch.timer = Task { @MainActor [weak batch] in
                    do { try await Task.sleep(until: window.deadline, clock: .continuous) } catch { return }
                    batch?.expire(count, missing)
                }
            }
        } onCancel: {
            Task { @MainActor in batch.finish(.failure(CancellationError())) }
        }
        try Task.checkCancellation()
        return result
    }

    private func completeIfReady(_ count: Int) {
        if values.count == count { finish(.success((0..<count).map { values[$0]! })) }
    }

    private func expire(_ count: Int, _ missing: (@MainActor () -> Value)?) {
        guard waiting != nil else { return }
        guard let missing else { finish(.failure(ServiceFailure.busy)); return }
        finish(.success((0..<count).map { values[$0] ?? missing() }))
    }

    private func finish(_ result: Result<[Value], Error>) {
        guard let continuation = waiting else { return }
        waiting = nil
        timer?.cancel()
        for worker in workers { worker.cancel() }
        workers.removeAll()
        values.removeAll()
        continuation.resume(with: result)
    }
}
