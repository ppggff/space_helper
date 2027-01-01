import Foundation
import Observation

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

@MainActor
func eventually(_ condition: () -> Bool, timeoutSeconds: Int = 10) async -> Bool {
    for _ in 0..<(timeoutSeconds * 1000) {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(1))
    }
    return condition()
}

@MainActor
final class ChangeCount {
    private(set) var count = 0
    private let read: () -> Void

    init(_ read: @escaping () -> Void) {
        self.read = read
        observe()
    }

    private func observe() {
        withObservationTracking(read) { [weak self] in
            MainActor.assumeIsolated {
                self?.count += 1
                self?.observe()
            }
        }
    }
}
