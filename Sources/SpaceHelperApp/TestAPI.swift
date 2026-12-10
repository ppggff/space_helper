import Darwin
import Foundation
import SpaceHelperCore

/// A line-oriented driver for the same model used by the monitoring window.
@MainActor
enum TestAPI {
    private struct Failure: LocalizedError, CustomStringConvertible {
        let description: String
        var errorDescription: String? { description }
        init(_ message: String) { description = message }
    }

    private struct Request: Decodable {
        let op: String
        let query, path, field, interval, scope: String?
        let visible, present, fuzzy: Bool?
        let timeoutMs, offset, limit: Int?
        let historyPollMaxSeconds: Double?

        func validatePage() throws {
            guard (offset ?? 0) >= 0, (1...1000).contains(limit ?? 100) else {
                throw Failure("offset must be nonnegative and limit must be in 1...1000")
            }
        }

        func page(count: Int) -> Range<Int> {
            let lower = min(offset ?? 0, count)
            return lower..<(lower + min(limit ?? 100, count - lower))
        }
    }

    private struct Options {
        let rootPath: String
        var progressive = false
        var sourceSnapshot: URL?
        var historyPollMaxSeconds = IndexController.defaultHistoryPollMaximumDelay

        init(_ arguments: [String]) throws {
            let usage = Failure("Usage: space-helper-app --test-api ROOT [--progressive] [--snapshot COPY] [--history-poll-max-seconds SECONDS]")
            var input = arguments.makeIterator()
            guard let root = input.next(), !root.isEmpty else { throw usage }
            rootPath = root
            while let option = input.next() {
                switch option {
                case "--progressive":
                    progressive = true
                case "--snapshot":
                    guard let path = input.next(), !path.isEmpty else { throw usage }
                    sourceSnapshot = URL(fileURLWithPath: path).resolvingSymlinksInPath()
                case "--history-poll-max-seconds":
                    guard let value = input.next().flatMap(Double.init), value.isFinite, value >= 1 else {
                        throw Failure("--history-poll-max-seconds requires a finite number of at least 1")
                    }
                    historyPollMaxSeconds = value
                default:
                    throw usage
                }
            }
        }
    }

    static func run(arguments: [String]) async throws {
        let options = try Options(arguments)
        let manager = FileManager.default
        let root = URL(fileURLWithPath: options.rootPath).standardizedFileURL.resolvingSymlinksInPath()
        var directory: ObjCBool = false
        guard manager.fileExists(atPath: root.path, isDirectory: &directory), directory.boolValue else {
            throw Failure("Test root is not a directory: \(root.path)")
        }
        let workspace = manager.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("space-helper-api-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: workspace, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: workspace) }
        let excludedWorkspace = PathRules.canonicalEventPath(workspace.path, under: root.path)
        let snapshot = workspace.appendingPathComponent("test.shidx")
        if let source = options.sourceSnapshot {
            try manager.copyItem(at: source, to: snapshot)
            let delta = SnapshotStore.deltaURL(for: source)
            if manager.fileExists(atPath: delta.path) {
                try manager.copyItem(at: delta, to: SnapshotStore.deltaURL(for: snapshot))
            }
        }
        let model = IndexViewModel(snapshotURL: snapshot,
                                   excludedPaths: [workspace.path, excludedWorkspace],
                                   reuseSnapshotExclusions: options.sourceSnapshot != nil)
        defer { model.prepareForTermination() }
        model.rootPath = root.path
        model.historyPollMaximumDelay = options.historyPollMaxSeconds
        model.startMonitoring()
        if options.progressive {
            while model.isMonitoring && model.recordsCount == 0 { try await Task.sleep(for: .milliseconds(5)) }
        } else { await model.waitForContent() }
        guard model.isMonitoring else { throw Failure(model.errorMessage ?? "Monitor failed to start") }

        signal(SIGPIPE, SIG_IGN)
        while let line = await Task.detached(operation: { readLine() }).value {
            let reply: [String: Any]
            var quit = false
            do {
                let request = try JSONDecoder().decode(Request.self, from: Data(line.utf8))
                try request.validatePage()
                let result = try await execute(request, model: model)
                reply = ["ok": true, "result": result]
                quit = request.op == "quit"
            } catch {
                reply = ["ok": false, "error": error.localizedDescription]
            }
            var bytes = try JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys])
            bytes.append(0x0a)
            try FileHandle.standardOutput.write(contentsOf: bytes)
            if quit { break }
        }
    }

    private static func execute(_ request: Request, model: IndexViewModel) async throws -> [String: Any] {
        switch request.op {
        case "quit":
            return [:]
        case "changes":
            return try changes(request, model: model)
        case "restart":
            if let maximum = request.historyPollMaxSeconds {
                guard maximum.isFinite, maximum >= 1 else {
                    throw Failure("historyPollMaxSeconds must be a finite number of at least 1")
                }
                model.historyPollMaximumDelay = maximum
            }
            model.stopMonitoring()
            while model.isStopping { try await Task.sleep(for: .milliseconds(10)) }
            model.startMonitoring()
            await model.waitForContent()
            guard model.isMonitoring else { throw Failure(model.errorMessage ?? "Restart failed") }
            return status(model)
        case "waitReady":
            await model.waitForContent()
            return status(model)
        case "status":
            return status(model)
        case "window":
            guard let visible = request.visible else { throw Failure("window requires visible") }
            model.setWindowVisible(visible)
            await model.waitForContent()
            return status(model)
        default:
            guard model.windowVisible else { throw Failure("Open the model window with window visible=true") }
        }

        switch request.op {
        case "rows":
            break
        case "search":
            guard let query = request.query else { throw Failure("search requires query") }
            guard let scope = FileSearchScope(rawValue: request.scope ?? "location") else {
                throw Failure("search.scope must be location or directory")
            }
            model.searchScope = scope
            model.fuzzySearch = request.fuzzy ?? false
            model.query = query
            model.refresh()
        case "open":
            guard let path = request.path,
                  let row = model.results.first(where: { model.relativePath($0.metadata.path) == path }),
                  !model.query.isEmpty || row.metadata.kind == .directory else {
                throw Failure("open requires a directory row or a search result in the current view")
            }
            model.open(row)
        case "parent":
            guard model.query.isEmpty else { throw Failure("Clear the search before using parent") }
            model.goToParent()
        case "sort":
            let fields: [String: DirectorySort] = ["name": .name, "allocated": .allocated, "logical": .logical,
                                                    "files": .files, "change": .change]
            guard let field = request.field.flatMap({ fields[$0] }), field != .change || model.query.isEmpty else {
                throw Failure("sort requires name, allocated, logical, files or change; change requires an empty search")
            }
            model.sort(by: field)
        case "detail":
            guard let path = request.path,
                  let item = model.results.first(where: { model.relativePath($0.metadata.path) == path }) else {
                throw Failure("detail requires a file row in the current view")
            }
            let detail = try await Task.detached { try FileSpaceDetail.read(item.metadata) }.value
            return ["path": path, "allocatedBytes": detail.allocated, "privateBytes": detail.privateBytes,
                    "linkCount": detail.links, "freeableBytes": detail.freeable]
        case "waitForRow":
            try await waitForRow(request, model: model)
        default:
            throw Failure("Unknown operation: \(request.op)")
        }
        await model.waitForContent(allowPreview: true)
        let table = model.tableResults
        let page = request.page(count: table.count)
        let rows: [[String: Any]] = table[page].map { row in
            var values: [String: Any] = ["path": model.relativePath(row.metadata.path), "kind": String(describing: row.metadata.kind),
                                         "logicalBytes": row.displayLogicalSize, "allocatedBytes": row.displayAllocatedSize,
                                         "fileCount": row.displayFileCount]
            if let hit = model.searchHighlights[row.id] {
                values["nameHighlights"] = hit.nameRanges.map { [$0.lowerBound, $0.upperBound] }
                values["parentHighlights"] = hit.parentRanges.map { [$0.lowerBound, $0.upperBound] }
            }
            return values
        }
        return ["directory": relativeDirectory(model), "query": model.query,
                "sort": String(describing: model.tableSortField), "ascending": model.tableAscending,
                "count": table.count, "offset": page.lowerBound, "rows": rows]
    }

    private static func relativeDirectory(_ model: IndexViewModel) -> String {
        model.currentDirectoryPath == model.rootPath ? "." : model.relativePath(model.currentDirectoryPath)
    }

    private static func status(_ model: IndexViewModel) -> [String: Any] {
        let monitor = model.monitoringStatus
        return ["root": model.rootPath, "directory": relativeDirectory(model), "query": model.query,
         "partialScan": model.isScanningFirstIndex, "windowVisible": model.windowVisible, "monitoring": model.isMonitoring,
         "statusText": model.statusText, "records": model.recordsCount, "allocatedBytes": model.totals.allocatedSize,
         "issueCount": monitor?.totalIssueCount ?? 0,
         "permissionIssueCount": (monitor?.issueCounts[EACCES] ?? 0) + (monitor?.issueCounts[EPERM] ?? 0),
         "processedEventID": monitor?.processedEventID ?? 0, "incomplete": monitor?.hasIncompleteSubtrees ?? true, "caughtUp": monitor?.eventQueueCaughtUp ?? false,
         "historyPollMaxSeconds": monitor?.historyPollMaximumDelay ?? model.historyPollMaximumDelay,
         "rootSessionDeltaBytes": model.sessionChangeBytes,
         "rootNetBytesPerSecond": model.changeRatePerSecond]
    }

    private static func waitForRow(_ request: Request, model: IndexViewModel) async throws {
        guard let path = request.path, !path.isEmpty, !path.hasPrefix("/") else {
            throw Failure("waitForRow requires a root-relative row path")
        }
        let timeout = request.timeoutMs ?? 10_000
        guard (0...300_000).contains(timeout) else { throw Failure("timeoutMs must be in 0...300000") }
        let target = PathRules.join(model.rootPath, path)
        let present = request.present ?? true
        let deadline = ContinuousClock.now + .milliseconds(timeout)
        while model.results.contains(where: { $0.metadata.path == target }) != present {
            guard ContinuousClock.now < deadline else { throw Failure("Timed out waiting for row \(path), present=\(present)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private static func changes(_ request: Request, model: IndexViewModel) throws -> [String: Any] {
        let intervals: [String: ChangeInterval] = Dictionary(uniqueKeysWithValues: ChangeInterval.allCases.map {
            (String(describing: $0), $0)
        })
        if let key = request.interval {
            guard let interval = intervals[key] else { throw Failure("Unknown interval: \(key)") }
            model.changeInterval = interval
        }
        let directory: String
        if let path = request.path {
            guard !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else {
                throw Failure("changes.path must be relative to the monitored root")
            }
            directory = path == "." ? model.rootPath : PathRules.normalize(PathRules.join(model.rootPath, path))
        } else { directory = model.currentDirectoryPath }
        guard let report = model.historyReport(at: directory) else { throw Failure("History unavailable") }
        let paths = report.children.keys.sorted()
        let page = request.page(count: paths.count)
        let rows: [[String: Any]] = paths[page].map { path in
            ["path": model.relativePath(path), "deltaBytes": report.children[path] ?? 0]
        }
        let trend = report.trend.map { chart -> Any in
            ["fromUnixSeconds": chart.from.timeIntervalSince1970, "throughUnixSeconds": chart.through.timeIntervalSince1970,
             "resolutionSeconds": chart.resolution, "points": chart.points.map { point in
                 ["unixSeconds": point.date.timeIntervalSince1970, "deltaBytes": point.deltaBytes, "netBytes": point.netBytes] as [String: Any]
             }]
        } ?? NSNull()
        return ["directory": directory == model.rootPath ? "." : model.relativePath(directory),
                "interval": String(describing: model.changeInterval), "directoryNetBytes": report.net,
                "correctionBytes": report.correction, "correctionsBySource": report.sources,
                "incompleteCoverage": report.incompleteCoverage, "limitedDetail": report.limited,
                "gap": report.gap, "resolutionSeconds": report.resolution, "fromUnixSeconds": report.from.timeIntervalSince1970,
                "fullHistory": report.complete, "rootSessionDeltaBytes": report.rootSession,
                "directoryNetBytesPerSecond": report.directoryRate, "rootNetBytesPerSecond": report.rootRate, "trend": trend,
                "count": paths.count, "offset": page.lowerBound, "rows": rows]

    }
}
