import Foundation
import SpaceHelperCore

/// Opens datasets for writing in the app and its service. A dataset is one index with its
/// history, named by its snapshot file. Two writers would overwrite each other.
/// Other processes are kept out by the lock on the application data.
package final class DatasetOwner: @unchecked Sendable {
    package static let shared = DatasetOwner()

    package struct InUse: LocalizedError {
        package var errorDescription: String? { "这份索引正在使用中" }
    }

    /// Another disk, or none, is at the path of the dataset.
    package struct NotConnected: LocalizedError {
        package var errorDescription: String? { "磁盘未连接" }
    }

    /// The disk is mounted elsewhere, and the index could not be rewritten for that path.
    package struct NotRelocated: LocalizedError {
        package var errorDescription: String? { "磁盘换了路径，索引暂时无法更新" }
    }

    /// The time until a start is repeated that gave way to an eject request or
    /// lost its disk. The disk can still be there, or be back, without anything
    /// that announces it. Nil for other errors.
    package static func retryDelay(after error: Error) -> TimeInterval? {
        switch error {
        case MonitoringError.rootUnavailable, MonitoringError.ejectRequested, is NotConnected: IndexController.unmountWait
        // For example a full startup disk.
        case is NotRelocated: 60
        default: nil
        }
    }

    private struct Weak { weak var session: MonitoringSession? }
    private let state = NSCondition()
    private var sessions: [URL: Weak] = [:]
    private var opening: Set<URL> = []

    /// Waits for a previous session that is closing, and repeats a close that failed.
    /// Throws `InUse` while another session has the dataset. `volumeUUID` names
    /// the disk of the dataset if that is not the startup disk. Nothing is
    /// opened while that disk is not at the path: history read for another disk
    /// would count as unusable, and the next save would replace it.
    package func open(root: String, volumeUUID: String? = nil, files: MonitoringFiles, activity: SpaceActivity, writer: ChangeHistoryStore.Writer,
                      exclusions: Set<String>, scopeExclusions: Set<String>, reuseSnapshotExclusions: Bool = false,
                      latency: TimeInterval? = nil,
                      historyPollMaximumDelay: TimeInterval = IndexController.defaultHistoryPollMaximumDelay,
                      recorder: DiagnosticsRecorder? = nil,
                      onOpened: (IndexController) -> Void = { _ in }) throws -> MonitoringSession {
        let key = files.snapshot.standardizedFileURL
        state.lock()
        while opening.contains(key) { state.wait() }
        opening.insert(key)
        let previous = sessions[key]?.session
        state.unlock()
        defer {
            state.withLock {
                opening.remove(key)
                state.broadcast()
            }
        }
        if let previous, try !previous.finishClosing() { throw InUse() }
        if let volumeUUID {
            guard let expected = UUID(uuidString: volumeUUID), RootIdentity.read(root)?.volumeUUID == expected else { throw NotConnected() }
        }
        let session = try MonitoringSession(root: root, volumeUUID: volumeUUID, files: files, activity: activity, writer: writer,
            exclusions: exclusions, scopeExclusions: scopeExclusions, reuseSnapshotExclusions: reuseSnapshotExclusions,
            latency: latency, historyPollMaximumDelay: historyPollMaximumDelay, recorder: recorder, onOpened: onOpened)
        state.withLock {
            sessions = sessions.filter { $0.value.session != nil }
            sessions[key] = Weak(session: session)
        }
        return session
    }
}
