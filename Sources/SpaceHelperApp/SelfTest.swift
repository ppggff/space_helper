import Foundation
import SpaceHelperCore

/// Shared by the packaging layout checks and the UI benchmark. Behavior tests
/// live in SpaceHelperAppTests and are not part of the application.
@MainActor
enum SelfTest {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    static func benchmark(root rootPath: String) async throws {
        let root = URL(fileURLWithPath: rootPath).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw Failure("UI benchmark root is not a directory")
        }
        // Keep the snapshot and all sidecars together on the benchmark volume.
        let workspace = root.deletingLastPathComponent()
            .appendingPathComponent(".space-helper-ui-benchmark-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: workspace) }
        let snapshotURL = workspace.appendingPathComponent("index.shidx")
        let model = IndexViewModel(snapshotURL: snapshotURL)
        defer { model.prepareForTermination() }
        model.rootPath = root.path

        let started = ContinuousClock.now
        model.startMonitoring()
        guard await wait(until: { !model.isLoading }, timeoutSeconds: 180),
              model.recordsCount > 0,
              model.errorMessage == nil,
              model.results.contains(where: { $0.metadata.kind == .directory }) else {
            throw Failure("UI benchmark initialization failed")
        }
        let readyMilliseconds = milliseconds(since: started)

        for query in ["missing-1", "missing-2", "file-0002", "file-0001"] {
            model.query = query
            model.refresh()
        }
        let searchStarted = ContinuousClock.now
        guard await wait(until: { !model.isLoading && model.results.count == 100 }, timeoutSeconds: 30),
              model.results.allSatisfy({ $0.metadata.name.contains("file-0001") }) else {
            throw Failure("UI benchmark search failed")
        }
        let searchMilliseconds = milliseconds(since: searchStarted)
        let searchResultCount = model.results.count
        try? await Task.sleep(for: .milliseconds(200))
        guard model.results.allSatisfy({ $0.metadata.name.contains("file-0001") }) else {
            throw Failure("UI benchmark applied a stale result")
        }

        model.query = ""
        model.refresh()
        guard await wait(until: { !model.isLoading }, timeoutSeconds: 30),
              let directory = model.results.first(where: { $0.metadata.kind == .directory }) else {
            throw Failure("UI benchmark root listing failed")
        }
        let browseStarted = ContinuousClock.now
        model.open(directory)
        guard await wait(until: { !model.isLoading && model.currentDirectoryPath == directory.metadata.path && !model.results.isEmpty }, timeoutSeconds: 30) else {
            throw Failure("UI benchmark directory navigation failed")
        }
        let browseMilliseconds = milliseconds(since: browseStarted)
        let recordCount = model.recordsCount

        let stopStarted = ContinuousClock.now
        model.stopMonitoring()
        guard await wait(until: { !model.isStopping }, timeoutSeconds: 180), model.errorMessage == nil else {
            throw Failure("UI benchmark stop failed")
        }
        print("UIBENCH records=\(recordCount) ready_ms=\(readyMilliseconds) search_ms=\(searchMilliseconds) browse_ms=\(browseMilliseconds) stop_ms=\(milliseconds(since: stopStarted)) search_results=\(searchResultCount)")
    }

    private static func wait(until condition: () -> Bool, timeoutSeconds: Int = 10) async -> Bool {
        for _ in 0..<(timeoutSeconds * 1000) {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return condition()
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let components = start.duration(to: .now).components
        return (Double(components.seconds) + Double(components.attoseconds) / 1_000_000_000_000_000_000) * 1000
    }
}
