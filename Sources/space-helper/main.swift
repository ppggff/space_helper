import Foundation
import SpaceHelperCore

@main
struct SpaceHelperCommand {
    static func main() {
        do { try run() }
        catch {
            print(error.localizedDescription, to: &standardError)
            exit(EXIT_FAILURE)
        }
    }

    static func run() throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard let command = arguments.first else {
            printUsage()
            return
        }
        switch command {
        case "scan":
            try scan(arguments)
        case "search":
            try search(arguments)
        case "verify":
            try verify(arguments)
        case "watch":
            try watch(arguments)
        case "benchmark":
            try benchmark(arguments)
        case "export-history":
            guard arguments.count == 3 else {
                throw CommandError.invalidArguments("export-history requires an input manifest and a new output file")
            }
            try ChangeHistoryStore.exportJSON(from: URL(fileURLWithPath: arguments[1]),
                                              to: URL(fileURLWithPath: arguments[2]))
        case "live-diagnostics":
            try LiveDiagnostics.runCommand(Array(arguments.dropFirst()))
        case "help", "--help", "-h":
            printUsage()
        default:
            printUsage()
            throw CommandError.invalidArguments("Unknown command: \(command)")
        }
    }

    static func buildStore(root: String, scanner: DirectoryScanner) throws -> (IndexStore, ScanProgress) {
        let scanCursor = FSEventsWatcher.currentEventID(for: root)
        let (store, progress) = try scanner.buildReplacementIndex(root: root)
        let finalizationStarted = ContinuousClock.now
        store.recordScanCoverage(excludedPaths: scanner.excludedPaths, issues: progress.issues, since: scanCursor)
        let finalization = finalizationStarted.duration(to: .now).components
        let elapsed = progress.elapsed + Double(finalization.seconds) + Double(finalization.attoseconds) / 1e18
        return (store, ScanProgress(issues: progress.issues, directoriesVisited: progress.directoriesVisited, elapsed: elapsed))
    }

    static func scan(_ arguments: [String]) throws {
        guard let root = arguments[safe: 1] else {
            throw CommandError.invalidArguments("scan requires a root path")
        }
        let output = option("--output", in: arguments).map(URL.init(fileURLWithPath:))
        let recorder = try diagnosticsRecorder(in: arguments)
        defer { recorder?.flush() }
        let diagnosticURL = option("--diagnostics", in: arguments).map(URL.init(fileURLWithPath:))
        let internalPaths = [output, output.map(SnapshotStore.deltaURL(for:)), diagnosticURL].compactMap { $0?.path }
        var scanner = DirectoryScanner(excludedPaths: excludedPaths(in: arguments).union(internalPaths))
        if let value = option("--workers", in: arguments) {
            guard let workers = Int(value), (1...16).contains(workers) else {
                throw CommandError.invalidArguments("--workers must be in 1...16")
            }
            scanner.workers = workers
        }
        let (store, progress) = try buildStore(root: root, scanner: scanner)
        let snapshotStore = SnapshotStore()
        if let output {
            let uuid = FSEventsWatcher.volumeUUID(for: store.rootPath)
            try snapshotStore.save(snapshotStore.makeSnapshot(from: store, fsEventsUUID: uuid), to: output)
        }
        let summary = ScanSummary(
            root: store.rootPath,
            records: store.recordCount,
            directoriesVisited: progress.directoriesVisited,
            issues: progress.issues.count,
            elapsedMilliseconds: progress.elapsed * 1000,
            totals: store.totals(at: store.rootPath) ?? .zero
        )
        if let recorder {
            var event = DiagnosticsEvent(category: "scan")
            event.records = summary.records
            event.directories = summary.directoriesVisited
            event.durationMilliseconds = summary.elapsedMilliseconds
            event.issueCount = summary.issues
            event.allocatedBytes = summary.totals.allocatedSize
            event.details["peakScanDirectoryPaths"] = String(store.peakScanDirectoryPaths)
            recorder.record(event)
        }
        try printJSON(summary)
    }

    static func search(_ arguments: [String]) throws {
        guard let snapshotPath = arguments[safe: 1], let query = arguments[safe: 2] else {
            throw CommandError.invalidArguments("search requires a snapshot and query")
        }
        let limit = option("--limit", in: arguments).flatMap(Int.init) ?? 100
        let minimumSize = option("--min-allocated", in: arguments).flatMap(UInt64.init) ?? 0
        let snapshotStore = SnapshotStore()
        let snapshot = try snapshotStore.load(from: URL(fileURLWithPath: snapshotPath))
        let store = snapshotStore.store(from: snapshot)
        let results = store.search(query, minimumAllocatedSize: minimumSize, limit: limit)
        for result in results {
            let metadata = result.metadata
            print("\(metadata.path)\t\(metadata.logicalSize)\t\(metadata.allocatedSize)")
        }
        print("results=\(results.count)", to: &standardError)
    }

    static func verify(_ arguments: [String]) throws {
        guard let snapshotPath = arguments[safe: 1], let root = arguments[safe: 2] else {
            throw CommandError.invalidArguments("verify requires a snapshot and root path")
        }
        let snapshotURL = URL(fileURLWithPath: snapshotPath)
        let snapshotStore = SnapshotStore()
        let snapshot = try snapshotStore.load(from: snapshotURL, expectedRoot: root)
        let persisted = snapshotStore.store(from: snapshot)
        let scanner = DirectoryScanner(excludedPaths: excludedPaths(in: arguments).union([snapshotURL.path, SnapshotStore.deltaURL(for: snapshotURL).path]))
        let (fresh, progress) = try buildStore(root: root, scanner: scanner)
        guard progress.issues.isEmpty else {
            throw CommandError.invalidArguments("Fresh scan has \(progress.issues.count) inaccessible or invalid paths")
        }
        let persistedRecords = persisted.records
        let persistedTotals = persisted.totals
        let freshTotals = fresh.totals
        var compared = 0
        try fresh.forEachRecord { record in
            guard let saved = persistedRecords[record.path] else {
                throw CommandError.invalidArguments("Snapshot is missing \(record.path)")
            }
            if record.kind == .directory {
                guard saved.identity == record.identity, saved.kind == record.kind else {
                    throw CommandError.invalidArguments("Snapshot directory identity mismatch at \(record.path)")
                }
            } else {
                guard saved == record else {
                    throw CommandError.invalidArguments("Snapshot metadata mismatch at \(record.path)")
                }
            }
            compared += 1
        }
        try fresh.forEachRecord { record in
            guard record.kind == .directory else { return }
            let savedTotals = persistedTotals[record.path]
            let currentTotals = freshTotals[record.path]
            guard savedTotals == currentTotals else {
                throw CommandError.invalidArguments("Snapshot totals mismatch at \(record.path): saved \(String(describing: savedTotals)), fresh \(String(describing: currentTotals))")
            }
        }
        guard compared == persistedRecords.count else {
            throw CommandError.invalidArguments("Snapshot count mismatch: fresh \(compared), persisted \(persistedRecords.count)")
        }
        try printJSON(VerificationSummary(
            records: compared,
            totals: freshTotals[fresh.rootPath] ?? .zero
        ))
    }

    static func watch(_ arguments: [String]) throws {
        guard let root = arguments[safe: 1] else {
            throw CommandError.invalidArguments("watch requires a root path")
        }
        let latency: TimeInterval?
        if arguments.contains("--fsevents-latency-ms") {
            guard let value = option("--fsevents-latency-ms", in: arguments).flatMap(Double.init),
                  value.isFinite, value >= 0 else {
                throw CommandError.invalidArguments("--fsevents-latency-ms requires a finite, nonnegative number")
            }
            latency = value / 1_000
        } else {
            latency = nil
        }
        var historyPollMaximum = IndexController.defaultHistoryPollMaximumDelay
        if arguments.contains("--history-poll-max-seconds") {
            guard let value = option("--history-poll-max-seconds", in: arguments).flatMap(Double.init),
                  value.isFinite, value >= 1 else {
                throw CommandError.invalidArguments("--history-poll-max-seconds requires a finite number of at least 1")
            }
            historyPollMaximum = value
        }
        let duration = option("--duration", in: arguments).flatMap(Double.init) ?? 10
        let catchupTimeout = option("--catchup-timeout", in: arguments).flatMap(Double.init) ?? 0
        let catchupStable = max(0.1, option("--catchup-stable", in: arguments).flatMap(Double.init) ?? 2)
        let snapshotURL = option("--snapshot", in: arguments).map(URL.init(fileURLWithPath:))
        let snapshotStore = SnapshotStore()
        var savedSnapshot: IndexSnapshot?
        if let snapshotURL, FileManager.default.fileExists(atPath: snapshotURL.path) {
            do {
                savedSnapshot = try snapshotStore.load(from: snapshotURL, expectedRoot: root)
            } catch SnapshotError.unsupportedVersion {
                // Monitoring can rebuild an incompatible cache from the volume.
                savedSnapshot = nil
            }
        }
        let store = savedSnapshot.map { snapshotStore.store(from: $0) }
        let recorder = try diagnosticsRecorder(in: arguments)
        defer { recorder?.flush() }
        let diagnosticURL = option("--diagnostics", in: arguments).map(URL.init(fileURLWithPath:))
        let internalPaths = [snapshotURL, snapshotURL.map(SnapshotStore.deltaURL(for:)), diagnosticURL].compactMap { $0?.path }
        let controller = IndexController(
            rootPath: root,
            store: store,
            savedFSEventsUUID: savedSnapshot?.fsEventsUUID,
            excludedPaths: excludedPaths(in: arguments).union(internalPaths),
            latency: latency,
            diagnostics: recorder,
            historyPollMaximumDelay: historyPollMaximum
        )
        let watchStarted = Date()
        try controller.start()
        if let snapshotURL {
            controller.configurePersistence(at: snapshotURL)
        }
        let initial = controller.withStore { store in
            WatchSummary(
                records: store.recordCount,
                lastEventID: store.lastEventID,
                totals: store.totals(at: store.rootPath) ?? .zero
            )
        }
        try printJSON(initial)
        var catchupSucceeded: Bool?
        if catchupTimeout > 0 {
            let deadline = watchStarted.addingTimeInterval(catchupTimeout)
            var caughtUpSince: Date?
            while Date() < deadline {
                let now = Date()
                if controller.currentStatus().eventQueueCaughtUp {
                    caughtUpSince = caughtUpSince ?? now
                    if now.timeIntervalSince(caughtUpSince ?? now) >= catchupStable {
                        break
                    }
                } else {
                    caughtUpSince = nil
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
            let status = controller.currentStatus()
            catchupSucceeded = status.eventQueueCaughtUp && caughtUpSince != nil
                && Date().timeIntervalSince(caughtUpSince ?? Date()) >= catchupStable
            var event = DiagnosticsEvent(category: "catchup")
            event.eventID = controller.withStore { $0.lastEventID }
            event.directories = status.lastRebuildDirectoryCount
            event.durationMilliseconds = Date().timeIntervalSince(watchStarted) * 1000
            event.details = [
                "caughtUp": String(catchupSucceeded == true),
                "eventQueueCaughtUp": String(status.eventQueueCaughtUp),
                "hasIncompleteSubtrees": String(status.hasIncompleteSubtrees),
                "pendingEvents": String(status.pendingEventCount),
                "recoveryEvents": String(status.recoveryEventCount),
                "deferredEvents": String(status.deferredEventCount),
                "deepQueue": String(status.queuedDeepScanCount),
                "activeDeepMilliseconds": String(status.activeDeepScanElapsedMilliseconds),
                "activeDeepKnownRecords": String(status.activeDeepScanKnownRecordCount),
                "oldestEventMilliseconds": String(status.oldestEventAgeMilliseconds),
                "stableSeconds": String(catchupStable),
                "uptime": String(ProcessInfo.processInfo.systemUptime)
            ]
            recorder?.record(event)
            print("catchup=\(catchupSucceeded == true) elapsed=\(Date().timeIntervalSince(watchStarted)) incomplete=\(status.hasIncompleteSubtrees) issues=\(status.totalIssueCount)")
        }
        if duration > 0 {
            Thread.sleep(forTimeInterval: duration)
        }
        try controller.flushCheckpoint()
        let final = controller.withStore { store in
            WatchSummary(
                records: store.recordCount,
                lastEventID: store.lastEventID,
                totals: store.totals(at: store.rootPath) ?? .zero
            )
        }
        try printJSON(final)
        print("status=\(controller.currentStatus())", to: &standardError)
        controller.stop()
        if catchupSucceeded == false {
            throw CommandError.invalidArguments("Event queue did not remain caught up for \(catchupStable) seconds within \(catchupTimeout) seconds")
        }
    }

    static func benchmark(_ arguments: [String]) throws {
        guard let root = arguments[safe: 1] else {
            throw CommandError.invalidArguments("benchmark requires a root path")
        }
        let runs = option("--runs", in: arguments).flatMap(Int.init) ?? 3
        guard runs > 0 else {
            throw CommandError.invalidArguments("--runs must be positive")
        }
        let scanner = DirectoryScanner(excludedPaths: excludedPaths(in: arguments))
        for run in 1...runs {
            try autoreleasepool {
                let (store, progress) = try buildStore(root: root, scanner: scanner)
                let summary = BenchmarkSummary(
                    run: run,
                    records: store.recordCount,
                    directoriesVisited: progress.directoriesVisited,
                    issues: progress.issues.count,
                    elapsedMilliseconds: progress.elapsed * 1000,
                    totals: store.totals(at: store.rootPath) ?? .zero
                )
                try printJSON(summary)
            }
        }
        if let query = option("--query", in: arguments) {
            let (store, _) = try buildStore(root: root, scanner: scanner)
            for run in 1...runs {
                let started = ContinuousClock.now
                let results = store.search(query)
                let duration = started.duration(to: .now).components
                let elapsed = (Double(duration.seconds) + Double(duration.attoseconds) / 1_000_000_000_000_000_000) * 1000
                print("search run=\(run) query=\(query) elapsedMilliseconds=\(elapsed) results=\(results.count)")
            }
        }
    }

    static func options(_ name: String, in arguments: [String]) -> [String] {
        var values: [String] = []
        var index = 0
        while index < arguments.count {
            if arguments[index] == name, let value = arguments[safe: index + 1] {
                values.append(value)
                index += 2
            } else {
                index += 1
            }
        }
        return values
    }

    static func excludedPaths(in arguments: [String]) -> Set<String> {
        Set(options("--exclude", in: arguments).map(PathRules.normalize))
    }

    static func diagnosticsRecorder(in arguments: [String]) throws -> DiagnosticsRecorder? {
        guard let path = option("--diagnostics", in: arguments) else { return nil }
        return try DiagnosticsRecorder(url: URL(fileURLWithPath: path))
    }

    static func option(_ name: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: name) else { return nil }
        return arguments[safe: index + 1]
    }

    static func printUsage() {
        print("""
        Usage:
          space-helper scan ROOT [--workers N] [--output SNAPSHOT] [--diagnostics LOG.jsonl] [--exclude PATH ...]
          space-helper search SNAPSHOT QUERY [--limit N] [--min-allocated BYTES]
          space-helper verify SNAPSHOT ROOT [--exclude PATH ...]
          space-helper watch ROOT [--snapshot SNAPSHOT] [--duration SECONDS] [--fsevents-latency-ms MS]
                                 [--history-poll-max-seconds SECONDS] [--diagnostics LOG.jsonl] [--exclude PATH ...]
          space-helper benchmark ROOT [--runs N] [--exclude PATH ...]
          space-helper export-history <history.activity.json> <new-output.json>
          space-helper live-diagnostics status | recording on | recording off
        """)
    }

    static func printJSON<T: Encodable>(_ value: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(value)
        print(String(decoding: data, as: UTF8.self))
    }
}

struct ScanSummary: Codable {
    let root: String
    let records: Int
    let directoriesVisited: Int
    let issues: Int
    let elapsedMilliseconds: Double
    let totals: DirectoryTotals
}

struct WatchSummary: Codable {
    let records: Int
    let lastEventID: UInt64
    let totals: DirectoryTotals
}

struct VerificationSummary: Codable {
    let records: Int
    let totals: DirectoryTotals
}

struct BenchmarkSummary: Codable {
    let run: Int
    let records: Int
    let directoriesVisited: Int
    let issues: Int
    let elapsedMilliseconds: Double
    let totals: DirectoryTotals
}

enum CommandError: Error, LocalizedError {
    case invalidArguments(String)

    var errorDescription: String? {
        switch self {
        case let .invalidArguments(message): message
        }
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

var standardError = FileHandle.standardError

extension FileHandle: @retroactive TextOutputStream {
    public func write(_ string: String) {
        write(Data(string.utf8))
    }
}
