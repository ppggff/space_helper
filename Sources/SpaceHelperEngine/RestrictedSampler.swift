import Foundation
import SpaceHelperProtocol

/// Confined to the ordinary monitor's main actor. A new subscription cannot
/// consume an old reply, even if the same tree was immediately re-enabled.
@MainActor
package final class RestrictedSampler {
    package typealias Query = (RestrictedRoot, @escaping (Result<TreeSize, RestrictedFailure>) -> Void) throws -> Void
    private let query: Query
    package var onSample: ((RestrictedRoot, TreeSize) -> Void)?
    private var tickets: [RestrictedRoot: UUID] = [:]
    private var lastRequest: [RestrictedRoot: UInt64] = [:]
    private var round: UInt64 = 0
    package private(set) var samples: [RestrictedRoot: TreeSize] = [:]
    package private(set) var failed: [RestrictedRoot: RestrictedFailure] = [:]

    package init(query: @escaping Query = { try Remote.aggregate($0, completion: $1) }) {
        self.query = query
    }

    package func poll(_ active: Set<RestrictedRoot>) {
        tickets = tickets.filter { active.contains($0.key) }
        samples = samples.filter { active.contains($0.key) }
        failed = failed.filter { active.contains($0.key) }
        lastRequest = lastRequest.filter { active.contains($0.key) }
        round &+= 1
        // Bound outstanding XPC requests during first scan and while macOS
        // approval is pending. Round robin prevents failures starving others.
        let ready = active.filter { tickets[$0] == nil }.sorted {
            (lastRequest[$0] ?? 0, $0.path) < (lastRequest[$1] ?? 0, $1.path)
        }
        for tree in ready.prefix(max(0, 24 - tickets.count)) {
            lastRequest[tree] = round
            let ticket = UUID()
            tickets[tree] = ticket
            do {
                try query(tree) { [weak self] size in
                    Task { @MainActor in self?.finish(tree, ticket: ticket, size: size) }
                }
            } catch { finish(tree, ticket: ticket, size: .failure(.unavailable)) }
        }
    }

    private func finish(_ tree: RestrictedRoot, ticket: UUID, size: Result<TreeSize, RestrictedFailure>) {
        guard tickets[tree] == ticket else { return }
        tickets[tree] = nil
        switch size {
        case .success(let value) where value.bytes >= 0 && value.files >= 0:
            failed[tree] = nil
            samples[tree] = value
            onSample?(tree, value)
        case .failure(let reason):
            samples[tree] = nil
            failed[tree] = reason
        default:
            samples[tree] = nil
            failed[tree] = .unavailable
        }
    }
}
