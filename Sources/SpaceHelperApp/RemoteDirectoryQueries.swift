import Foundation
import SpaceHelperCore
import SpaceHelperProtocol

/// The service has not opened its index yet and can answer soon.
struct IndexOpening: Error {
    static let retryDelay = Duration.milliseconds(500)
}

private extension DailyResponse {
    var missing: any Error { warming ? IndexOpening() : ServiceFailure.busy }
}

/// Reads one location through the background service. Replies for another root
/// are rejected, because the service can replace a location between requests.
@MainActor struct RemoteDirectoryQueries: DirectoryQueries {
    let id: UUID
    let rootPath: String
    var byPath = false
    var send: @Sendable (DailyRequest) async throws -> DailyResponse = { try await DailyConnection.send($0) }

    private func reply(_ request: DailyRequest) async throws -> DailyResponse {
        var request = request
        request.changesByPath = byPath
        let reply = try await send(request)
        // A location that waits for its turn to start has no root yet.
        if reply.warming && reply.root == nil { throw IndexOpening() }
        guard reply.root == rootPath else { throw ServiceFailure.busy }
        return reply
    }

    func chartHistory(now: Date, directory: String) async -> ActivityTrendHistory? {
        try? await reply(.init(op: .chart, id: id, directory: directory)).chart
    }

    func analysisPage(directory: String, interval: TimeInterval, threshold: RapidChangeThreshold,
                      options: AnalysisOptions, snapshotID: UUID?) async throws -> DirectoryAnalysis {
        let reply = try await reply(.init(op: .rapid, id: id, directory: directory, interval: interval,
                                          analysisSnapshot: snapshotID, rapidMinimumMB: threshold.rawValue,
                                          rapidDirection: .all, analysisOptions: options))
        guard let page = reply.analysis, snapshotID == nil || page.timeline != nil else { throw reply.missing }
        return page
    }

    func historicalDirectory(directory: String, at: Date, through: Date?,
                             lifetime: HistoricalPageLifetime?) async throws -> HistoricalDirectoryPage {
        let reply = try await reply(.init(op: .historicalDirectory, id: id, directory: directory, from: at, through: through))
        guard let page = reply.historicalDirectory else { throw ServiceFailure.busy }
        guard let token = page.analysisID else { throw ServiceFailure.incompatible }
        lifetime?.onRelease { [send, id, byPath] in
            _ = try? await send(.init(op: .releaseHistoricalPage, id: id, directory: directory,
                                      changesByPath: byPath, analysisSnapshot: token))
        }
        return page
    }

    func historicalRapid(directory: String, snapshotID: UUID, interval: TimeInterval, threshold: RapidChangeThreshold,
                         direction: RapidChangeDirection, depth: RapidDepth) async throws -> HistoricalRapidRows {
        let reply = try await reply(.init(op: .rapid, id: id, directory: directory, interval: interval,
                                          analysisSnapshot: snapshotID, rapidMinimumMB: threshold.rawValue,
                                          rapidDirection: direction, rapidDepth: depth))
        guard let rows = reply.historicalRapid else { throw ServiceFailure.incompatible }
        return rows
    }

    func rapidPage(directory: String, interval: TimeInterval, threshold: RapidChangeThreshold,
                   direction: RapidChangeDirection, depth: RapidDepth) async throws -> RapidChangePage {
        let reply = try await reply(.init(op: .rapid, id: id, directory: directory, interval: interval,
                                          rapidMinimumMB: threshold.rawValue, rapidDirection: direction, rapidDepth: depth))
        guard let page = reply.rapid else { throw reply.missing }
        return page
    }

    func coverageIssues() async -> [ScanIssue] {
        (try? await reply(.init(op: .coverage, id: id)).issues) ?? []
    }

    func directEntryCount(at path: String) async throws -> Int {
        let reply = try await reply(.init(op: .directoryCount, id: id, directory: path))
        guard let count = reply.directEntryCount else { throw reply.missing }
        return count
    }

    func directoryTotals(at path: String) async -> DirectoryTotals? {
        try? await reply(.init(op: .page, id: id, directory: path, visible: false)).directoryTotals
    }

    func activityReport(directory: String, interval: TimeInterval) async -> ActivityReport? {
        try? await reply(.init(op: .activity, id: id, directory: directory, interval: interval)).history
    }

    func activityPaths(_ paths: [String], includeHistory: Bool, interval: TimeInterval) async -> [String: ActivityPathStatus] {
        (try? await reply(.init(op: .paths, id: id, interval: interval, paths: paths,
                                includeHistory: includeHistory)).pathStates) ?? [:]
    }

    func preview(directory: String, interval: ChangeInterval, order: DirectoryRowOrder,
                 cached: DirectoryPresentation?) async -> DirectoryPreview? {
        guard let page = try? await reply(.init(op: .page, id: id, directory: directory, interval: interval.seconds)),
              let rows = page.rows, let report = page.history, !Task.isCancelled else { return nil }
        let job = Task.detached(priority: .userInitiated) { () -> DirectoryPreview? in
            guard !Task.isCancelled else { return nil }
            let content = DirectoryPresentation(rows: order.sortedPage(rows), totals: page.directoryTotals,
                                                uncoveredPaths: page.uncovered, changes: report.children,
                                                interval: interval, revision: page.revision, order: order)
            return Task.isCancelled ? nil : DirectoryPreview(content: content, report: report)
        }
        return await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
    }
}
