import Darwin
import Foundation
import SpaceHelperCore

@MainActor
enum LiveDiagnosticsReport {
    private struct Reply: Encodable {
        let ok: Bool
        var result: Status?
        var error: String?
    }

    private struct Status: Encodable {
        let protocolVersion = 1
        let pid: Int32
        let appVersion: String?
        let build: String?
        let sampledAt: Date
        let uptime: TimeInterval
        let selectedLocationID: UUID
        let recording: Bool
        let locations: [Location]
    }

    private struct Location: Encodable {
        let id: UUID
        let path: String
        let enabled: Bool
        let phase: String
        let records: Int
        let lastError: String?
        let sample: MonitorSample?
    }

    private struct MonitorSample: Encodable {
        let sampledUptime: TimeInterval
        let sampleAgeSeconds: TimeInterval
        let eventQueueCaughtUp: Bool
        let waitingForStartupHistory: Bool
        let coverageIncomplete: Bool
        let issueCount: Int
        let pendingEvents: Int
        let deferredEvents: Int
        let recoveryEvents: Int
        let recoveryRetryDelay: TimeInterval?
        let deepQueue: Int
        let activeDeepMilliseconds: Double
        let activeDeepKnownRecords: Int
        let processedEventID: UInt64
        let checkpointEventID: UInt64?
        let historyPollMaximumSeconds: TimeInterval
        let archiveWaitSeconds: TimeInterval?
        let startupHistory: StartupHistoryProgress?
        let lastError: String?

        init(_ status: MonitoringStatus, sampledUptime: TimeInterval, now: TimeInterval) {
            self.sampledUptime = sampledUptime
            sampleAgeSeconds = max(0, now - sampledUptime)
            eventQueueCaughtUp = status.eventQueueCaughtUp
            waitingForStartupHistory = status.isWaitingForStartupHistory
            coverageIncomplete = status.hasIncompleteSubtrees
            issueCount = status.totalIssueCount
            pendingEvents = status.pendingEventCount
            deferredEvents = status.deferredEventCount
            recoveryEvents = status.recoveryEventCount
            recoveryRetryDelay = status.recoveryRetryDelay
            deepQueue = status.queuedDeepScanCount
            activeDeepMilliseconds = status.activeDeepScanElapsedMilliseconds
            activeDeepKnownRecords = status.activeDeepScanKnownRecordCount
            processedEventID = status.processedEventID
            checkpointEventID = status.checkpointEventID
            historyPollMaximumSeconds = status.historyPollMaximumDelay
            startupHistory = status.startupHistory
            archiveWaitSeconds = status.startupHistory.flatMap { history in
                let end = history.archiveReadyUptime ?? (status.isWatching ? now : sampledUptime)
                return history.primaryDoneUptime.map { max(0, end - $0) }
            }
            lastError = status.lastError
        }
    }

    static func reply(to data: Data, catalog: MonitoringCatalog) -> Data {
        guard let request = try? JSONDecoder().decode(LiveDiagnosticsRequest.self, from: data) else {
            return failure("Invalid diagnostics request")
        }
        switch (request.op, request.enabled) {
        case ("status", nil):
            break
        case ("setRecording", .some(let enabled)):
            catalog.diagnosticsEnabled = enabled
        default:
            return failure("Unsupported diagnostics operation or parameters")
        }
        let uptime = ProcessInfo.processInfo.systemUptime
        let locations = catalog.fileLocations.map { location in
            let model = catalog.model(for: location.id)
            let cached = model?.cachedMonitoringStatus
            return Location(id: location.id, path: location.path, enabled: location.isEnabled,
                            phase: phase(of: model, status: cached?.status), records: model?.recordsCount ?? 0,
                            lastError: model?.errorText.map(catalog.interfaceLanguage.text),
                            sample: cached.map { MonitorSample($0.status, sampledUptime: $0.sampledUptime, now: uptime) })
        }
        let result = Status(pid: getpid(), appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
                            build: Bundle.main.infoDictionary?["CFBundleVersion"] as? String,
                            sampledAt: Date(), uptime: uptime, selectedLocationID: catalog.selectedID,
                            recording: catalog.diagnosticsEnabled, locations: locations)
        return encode(Reply(ok: true, result: result))
    }

    static func failure(_ message: String) -> Data {
        encode(Reply(ok: false, error: message))
    }

    private static func encode(_ reply: Reply) -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return (try? encoder.encode(reply)) ?? Data(#"{"ok":false,"error":"Could not encode diagnostics response"}"#.utf8)
    }

    private static func phase(of model: IndexViewModel?, status: MonitoringStatus?) -> String {
        guard let model else { return "stopped" }
        if model.isStopping { return "stopping" }
        if !model.isMonitoring { return "stopped" }
        guard let status else { return "starting" }
        if status.recoveryRetryDelay != nil { return "waitingForRecovery" }
        if status.isRebuilding { return "rebuilding" }
        if status.eventQueueCaughtUp { return "caughtUp" }
        if let history = status.startupHistory, history.verifiedUptime == nil {
            if history.primaryDoneUptime == nil { return "replayingStartupHistory" }
            if history.replayStartedUptime != nil { return "replayingStartupTail" }
            if status.isWaitingForStartupHistory { return "waitingForArchive" }
        }
        return "catchingUp"
    }
}
