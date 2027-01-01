import Foundation

public struct DiagnosticsEvent: Codable, Sendable {
    public var date = Date()
    public let category: String
    public var records: Int?
    public var directories: Int?
    public var events: Int?
    public var revision: UInt64?
    public var eventID: UInt64?
    public var durationMilliseconds: Double?
    public var queueWaitMilliseconds: Double?
    public var issueCount: Int?
    public var allocatedBytes: Int64?
    public var details: [String: String] = [:]

    public init(category: String) {
        self.category = category
    }
}

public final class DiagnosticsRecorder: @unchecked Sendable {
    private let queue: DispatchQueue
    private let budget: WorkBudget?
    private let lock = NSLock()
    public let url: URL
    public var previousURL: URL { url.deletingPathExtension().appendingPathExtension("previous.jsonl") }
    private let limitBytes: UInt64?
    private let minimumHistory: TimeInterval
    private let incidents: DiagnosticsRecorder?
    private var nextRotation: Date?
    private var enabled: Bool
    private var handle: FileHandle?
    private var writeOffset: UInt64 = 0
    private let encoder = JSONEncoder()
    private var buffer = Data()
    private var summaries = [String: ReconciliationSummary]()
    private var windowStart: Date?
    private var flushScheduled = false
    // Back off only this optional sink. Required checkpoints use their own
    // retry protocol, independent of diagnostics.
    private var retryAfter: TimeInterval = 0
    private var retryDelay: TimeInterval = 1

    public var isEnabled: Bool { lock.withLock { enabled } }

    public init(url: URL) throws {
        self.url = url
        queue = DispatchQueue(label: "com.spacehelper.diagnostics")
        budget = nil
        limitBytes = nil
        minimumHistory = 0
        incidents = nil
        enabled = true
        encoder.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = FileHandle(forWritingAtPath: url.path)
    }

    /// Opens the file on the writer queue only when the first event is recorded.
    public init(rotatingAt url: URL, limitBytes: UInt64, enabled: Bool, minimumHistory: TimeInterval = 0,
                preserveIncidents: Bool = false, summarizeReconciliations: Bool = false) {
        budget = summarizeReconciliations ? .shared : nil
        queue = budget?.logWriter ?? DispatchQueue(label: "com.spacehelper.diagnostics")
        self.minimumHistory = minimumHistory
        self.url = url
        self.limitBytes = limitBytes
        self.enabled = enabled
        incidents = preserveIncidents ? DiagnosticsRecorder(
            rotatingAt: url.deletingLastPathComponent().appendingPathComponent("incidents-" + url.lastPathComponent),
            limitBytes: 4 * 1024 * 1024, enabled: enabled
        ) : nil
        encoder.dateEncodingStrategy = .iso8601
        budget?.observeLimits(self) { recorder in
            recorder.queue.async { recorder.drain() }
        }
    }

    public func setEnabled(_ enabled: Bool) {
        lock.withLock {
            guard self.enabled != enabled else { return }
            self.enabled = enabled
            incidents?.setEnabled(enabled)
            if !enabled { queue.async { self.drain(); self.close() } }
        }
    }

    public func record(_ event: DiagnosticsEvent, preserve: Bool = false) {
        lock.withLock {
            guard enabled else { return }
            queue.async { self.receive(event, preserve: preserve) }
            if preserve { incidents?.record(event) }
        }
    }

    private func receive(_ event: DiagnosticsEvent, preserve: Bool) {
        guard budget != nil else { return append(event) }
        if let start = windowStart, event.date.timeIntervalSince(start) >= 1 || event.date < start {
            drain()
        }
        if !preserve && ReconciliationSummary.includes(event) {
            summaries[event.category, default: ReconciliationSummary()].add(event)
        } else if !preserve && event.category == "events" && event.details["failed"] == "false"
                    && event.details["fullRebuild"] == "false" && (event.durationMilliseconds ?? 0) < 50 {
            // Retain each batch, including the queue age and event cursor.
            append(event, buffered: true)
        } else {
            drain()
            append(event)
            return
        }
        if windowStart == nil { windowStart = event.date }
        if !flushScheduled {
            flushScheduled = true
            queue.asyncAfter(deadline: .now() + 1) {
                self.flushScheduled = false
                self.drain()
            }
        }
    }

    private func drain() {
        windowStart = nil
        for summary in summaries.values { append(summary.event, buffered: true) }
        summaries.removeAll(keepingCapacity: true)
        do { try writeBuffer() } catch { failedWrite() }
    }

    private func discardBuffer() {
        if !buffer.isEmpty {
            budget?.returnLogBytes(buffer.count)
            buffer = Data()
        }
    }

    private func writeBuffer() throws {
        guard !buffer.isEmpty else { return }
        defer { discardBuffer() }
        try handle?.write(contentsOf: buffer)
        writeOffset += UInt64(buffer.count)
        retryAfter = 0
        retryDelay = 1
    }

    private func failedWrite() {
        discardBuffer()
        close()
        retryAfter = ProcessInfo.processInfo.systemUptime + retryDelay
        retryDelay = min(60, retryDelay * 2)
    }

    private var checkSpaceAfter: TimeInterval = 0

    private func append(_ event: DiagnosticsEvent, buffered: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now >= retryAfter else { return }
        do {
            // No timer. Optional logging yields before the checkpoints do.
            if now >= checkSpaceAfter {
                try CheckpointSpace.system.check(url, optional: true)
                checkSpaceAfter = now + 30
            }
            var data = try encoder.encode(event)
            data.append(0x0a)
            if handle == nil { try openForAppend() }
            let offset = writeOffset + UInt64(buffer.count)
            if let limitBytes, offset > 0, offset + UInt64(data.count) > limitBytes, canRotate() {
                try writeBuffer()
                close()
                try removeIfPresent(previousURL)
                try FileManager.default.moveItem(at: url, to: previousURL)
                nextRotation = nil
                try openForAppend()
            }
            if buffered, buffer.count + data.count <= 16 * 1024, budget?.reserveLogBytes(data.count) == true {
                buffer.append(data)
            } else {
                try writeBuffer()
                try handle?.write(contentsOf: data)
                writeOffset += UInt64(data.count)
                retryAfter = 0
                retryDelay = 1
            }
        } catch {
            failedWrite()
        }
    }

    // The previous file is the only one discarded by a rotation. Use its
    // last write time so a restart cannot shorten the requested history.
    private func canRotate() -> Bool {
        guard minimumHistory > 0 else { return true }
        if nextRotation == nil {
            do {
                let last = try previousURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                nextRotation = (last ?? Date()).addingTimeInterval(minimumHistory)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                return true
            } catch {
                nextRotation = Date().addingTimeInterval(minimumHistory)
            }
        }
        return Date() >= (nextRotation ?? .distantFuture)
    }

    private func openForAppend() throws {
        let files = FileManager.default
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !files.fileExists(atPath: url.path) { files.createFile(atPath: url.path, contents: nil) }
        let file = try FileHandle(forWritingTo: url)
        writeOffset = try file.seekToEnd()
        handle = file
    }

    private func close() {
        try? handle?.close()
        handle = nil
        writeOffset = 0
    }

    private func removeIfPresent(_ url: URL) throws {
        do { try FileManager.default.removeItem(at: url) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { }
    }

    // Only the owner of this prefix may delete inactive or rotated logs.
    package static func clearInactive(in directory: URL, prefix: String, except recorders: [DiagnosticsRecorder]) throws {
        let files = FileManager.default
        guard files.fileExists(atPath: directory.path) else { return }
        let current = Set(recorders.flatMap { recorder in
            [recorder.url, recorder.previousURL, recorder.incidents?.url, recorder.incidents?.previousURL]
                .compactMap { $0?.resolvingSymlinksInPath().path }
        })
        for file in try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey]) {
            let stem = file.deletingPathExtension().lastPathComponent
            let name = stem.hasPrefix("incidents-") ? String(stem.dropFirst("incidents-".count)) : stem
            guard file.pathExtension == "jsonl", name.hasPrefix(prefix),
                  !current.contains(file.resolvingSymlinksInPath().path) else { continue }
            var id = name.dropFirst(prefix.count)
            if id.hasSuffix(".previous") { id = id.dropLast(".previous".count) }
            guard UUID(uuidString: String(id)) != nil,
                  try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            try files.removeItem(at: file)
        }
    }

    public func clear() throws {
        try queue.sync {
            windowStart = nil
            summaries.removeAll()
            discardBuffer()
            close()
            nextRotation = nil
            try removeIfPresent(url)
            try removeIfPresent(previousURL)
        }
        try incidents?.clear()
    }

    func recordStage(_ category: String, since start: TimeInterval,
                     until end: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        var event = DiagnosticsEvent(category: category)
        event.durationMilliseconds = (end - start) * 1000
        event.details = ["uptime": String(end)]
        record(event)
    }

    public func flush() {
        queue.sync {
            drain()
            try? handle?.synchronize()
        }
        incidents?.flush()
    }
}

/// Only successful, short, ordinary directory work can be summarized. Keep
/// the original record for a single observation and all exceptional routes.
private struct ReconciliationSummary {
    private var first: DiagnosticsEvent?
    private var count = 0
    private var rows = 0
    private var directories = 0
    private var total = 0.0
    private var maximum = 0.0

    static func includes(_ event: DiagnosticsEvent) -> Bool {
        guard let records = event.records, (0..<4096).contains(records),
              (event.durationMilliseconds ?? 0) < 50,
              (event.issueCount ?? 0) == 0 else { return false }
        let details = event.details
        switch event.category {
        case "deep_start": return true
        case "shallow_reconcile": return event.revision == 0
        case "deep_reconcile":
            return event.revision == 0 && details["installRoute"] == "direct"
                && details["unreadableBranches"] == "0" && details["replayedEvents"] == "0"
                && details["compactedReplay"] == "false" && details["receivedRootScanHint"] == "false"
                && details["promotedRootToDeepScan"] == "false"
                && (Int(details["knownRecords"] ?? "") ?? .max) < 4096
        default: return false
        }
    }

    mutating func add(_ event: DiagnosticsEvent) {
        if first == nil { first = event }
        count += 1
        rows += event.records ?? 0
        directories += event.directories ?? 0
        let elapsed = event.durationMilliseconds ?? 0
        total += elapsed
        maximum = max(maximum, elapsed)
    }

    var event: DiagnosticsEvent {
        let first = first!
        if count == 1 { return first }
        var result = DiagnosticsEvent(category: first.category + "_summary")
        result.date = first.date
        result.records = rows
        result.directories = directories
        result.durationMilliseconds = total
        result.details = ["samples": String(count), "maxMilliseconds": String(maximum)]
        return result
    }
}

/// Confined to one synchronous pass on the index queue. Keep the existing
/// events clock intact and report slow work that continues past that clock.
final class EventTailTiming {
    private let start = DispatchTime.now().uptimeNanoseconds
    private let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    var recorded: UInt64 = 0
    var scheduled: UInt64 = 0
    var accountingStarted: UInt64 = 0
    var clonesFinished: UInt64?
    var historyRequested: UInt64?
    var historyAcquired: UInt64?
    var historyFinished: UInt64 = 0

    func finish(to recorder: DiagnosticsRecorder, count: Int, cursor: UInt64, source: ActivitySource) {
        let end = DispatchTime.now().uptimeNanoseconds
        guard end - start >= 50_000_000 else { return }
        let thread = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpu
        var event = DiagnosticsEvent(category: "event_batch_tail")
        event.events = count
        event.eventID = cursor
        event.durationMilliseconds = Double(end - start) / 1e6
        event.details["source"] = source.rawValue
        event.details["startUptime"] = String(Double(start) / 1e9)
        event.details["endUptime"] = String(Double(end) / 1e9)
        event.details["threadCPUMilliseconds"] = String(Double(thread) / 1e6)
        var previous = start
        func stage(_ key: String, _ stamp: UInt64) {
            event.details[key] = String(Double(stamp - previous) / 1e6)
            previous = stamp
        }
        stage("diagnosticsMilliseconds", recorded)
        stage("scheduleSaveMilliseconds", scheduled)
        stage("cleanupMilliseconds", accountingStarted)
        if let clonesFinished { stage("cloneMilliseconds", clonesFinished) }
        if let historyRequested, let historyAcquired {
            stage("prepareHistoryMilliseconds", historyRequested)
            stage("historyLockWaitMilliseconds", historyAcquired)
            stage("historyCommitMilliseconds", historyFinished)
        } else {
            stage("finishBatchMilliseconds", historyFinished)
        }
        stage("caughtUpMilliseconds", end)
        recorder.record(event, preserve: end - start >= 1_000_000_000)
    }
}
