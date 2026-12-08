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
    private let handle: FileHandle?

    public init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = FileHandle(forWritingAtPath: url.path)
    }

    public func record(_ event: DiagnosticsEvent) {
        queue.async { [handle] in
            guard let handle else { return }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            guard var data = try? encoder.encode(event) else { return }
            data.append(0x0A)
            try? handle.write(contentsOf: data)
        }
    }

    func recordStage(_ category: String, since start: TimeInterval) {
        let end = ProcessInfo.processInfo.systemUptime
        var event = DiagnosticsEvent(category: category)
        event.durationMilliseconds = (end - start) * 1000
        event.details = ["uptime": String(end)]
        record(event)
    }

    public func flush() {
        queue.sync {
            try? handle?.synchronize()
        }
    }
}
