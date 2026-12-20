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
    private let queue = DispatchQueue(label: "com.spacehelper.diagnostics")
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

    public var isEnabled: Bool { lock.withLock { enabled } }

    public init(url: URL) throws {
        self.url = url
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
                preserveIncidents: Bool = false) {
        self.minimumHistory = minimumHistory
        self.url = url
        self.limitBytes = limitBytes
        self.enabled = enabled
        incidents = preserveIncidents ? DiagnosticsRecorder(
            rotatingAt: url.deletingLastPathComponent().appendingPathComponent("incidents-" + url.lastPathComponent),
            limitBytes: 4 * 1024 * 1024, enabled: enabled
        ) : nil
        encoder.dateEncodingStrategy = .iso8601
    }

    public func setEnabled(_ enabled: Bool) {
        lock.withLock {
            guard self.enabled != enabled else { return }
            self.enabled = enabled
            incidents?.setEnabled(enabled)
            if !enabled { queue.async { self.close() } }
        }
    }

    public func record(_ event: DiagnosticsEvent, preserve: Bool = false) {
        lock.withLock {
            guard enabled else { return }
            queue.async { self.append(event) }
            if preserve { incidents?.record(event) }
        }
    }

    private func append(_ event: DiagnosticsEvent) {
        do {
            var data = try encoder.encode(event)
            data.append(0x0a)
            if handle == nil { try openForAppend() }
            if let limitBytes, writeOffset > 0, writeOffset + UInt64(data.count) > limitBytes, canRotate() {
                close()
                try removeIfPresent(previousURL)
                try FileManager.default.moveItem(at: url, to: previousURL)
                nextRotation = nil
                try openForAppend()
            }
            try handle?.write(contentsOf: data)
            writeOffset += UInt64(data.count)
        } catch {
            close()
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
            try? handle?.synchronize()
        }
        incidents?.flush()
    }
}
