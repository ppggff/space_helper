import CoreServices
import Darwin
import Foundation

public struct FileSystemEvent: Sendable, Equatable {
    public let path: String
    public let flags: UInt32
    public let eventID: UInt64
    // Keep the first cursor when several notifications share one pending read.
    // eventID is still the upper cursor used for persistence.
    let firstEventID: UInt64

    var uncertaintyFlags: UInt32 {
        flags & UInt32(kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped |
                       kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagRootChanged)
    }

    public init(path: String, flags: UInt32, eventID: UInt64) {
        self.init(path: path, flags: flags, eventID: eventID, firstEventID: eventID)
    }

    init(path: String, flags: UInt32, eventID: UInt64, firstEventID: UInt64) {
        self.path = path
        self.flags = flags
        self.eventID = eventID
        self.firstEventID = firstEventID
    }
}

private final class FSEventsContext {
    let handler: ([FileSystemEvent]) -> Void
    let lock = NSLock()
    var latestEventID: UInt64
    let volumeRelative: Bool
    let aliases: [(physical: String, requested: String)]

    init(sinceWhen: UInt64, volumeRelative: Bool, aliases: [(String, String)], handler: @escaping ([FileSystemEvent]) -> Void) {
        self.latestEventID = sinceWhen == UInt64(kFSEventStreamEventIdSinceNow) ? 0 : sinceWhen
        self.volumeRelative = volumeRelative
        self.aliases = aliases
        self.handler = handler
    }

    func receive(
        count: Int,
        eventPaths: UnsafeMutableRawPointer,
        flags: UnsafePointer<FSEventStreamEventFlags>,
        ids: UnsafePointer<FSEventStreamEventId>
    ) {
        let paths = unsafeBitCast(eventPaths, to: NSArray.self)
        var events: [FileSystemEvent] = []
        events.reserveCapacity(count)
        lock.lock()
        for index in 0..<count {
            guard let path = paths[index] as? String else { continue }
            latestEventID = max(latestEventID, ids[index])
            var absolute = volumeRelative && !path.hasPrefix("/") ? "/" + path : path
            if volumeRelative && !absolute.isEmpty { absolute = StartupLayout.deviceEvent(absolute) }
            if !aliases.isEmpty {
                let physical = PathRules.canonicalEventPath(absolute, under: "/")
                if let alias = aliases.first(where: { PathRules.contains(physical, under: $0.physical) }) {
                    absolute = alias.requested + physical.dropFirst(alias.physical.count)
                }
            }
            events.append(FileSystemEvent(path: absolute, flags: flags[index], eventID: ids[index]))
        }
        lock.unlock()
        handler(events)
    }
}

protocol FileSystemWatching: AnyObject {
    func start() -> Bool
    func stop()
    func flushPendingEvents()
    var latestEventID: UInt64 { get }
}

public final class FSEventsWatcher: FileSystemWatching {
    public static let defaultLatency: CFTimeInterval = 0.2

    private let paths: [String]
    private let sinceWhen: UInt64
    private let latency: CFTimeInterval
    private let watchRoots: Bool
    private let context: FSEventsContext
    private let queue = DispatchQueue(label: "space-helper.fsevents", qos: .utility)
    private let lifecycleLock = NSLock()
    private var stream: FSEventStreamRef?

    public convenience init(
        paths: [String],
        sinceWhen: UInt64 = UInt64(kFSEventStreamEventIdSinceNow),
        latency: CFTimeInterval = FSEventsWatcher.defaultLatency,
        handler: @escaping ([FileSystemEvent]) -> Void
    ) {
        self.init(paths: paths, sinceWhen: sinceWhen, latency: latency, watchRoots: true, handler: handler)
    }

    init(paths: [String], sinceWhen: UInt64, latency: CFTimeInterval, watchRoots: Bool,
         handler: @escaping ([FileSystemEvent]) -> Void) {
        self.watchRoots = watchRoots
        // Subscribe to the actual directory even when a component such as
        // /var or /tmp is a symlink. Keep the requested spelling in the index.
        self.paths = paths.map { path in
            guard watchRoots, path != "/", let resolved = realpath(path, nil) else { return path }
            defer { free(resolved) }
            return String(cString: resolved)
        }
        self.sinceWhen = sinceWhen
        self.latency = latency
        let aliases = zip(self.paths, paths).filter { $0 != $1 }.map {
            (PathRules.canonicalEventPath($0, under: "/"), PathRules.normalize($1))
        }.sorted { $0.0.count > $1.0.count }
        context = FSEventsContext(sinceWhen: sinceWhen, volumeRelative: paths == ["/"], aliases: aliases, handler: handler)
    }

    public func start() -> Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        guard stream == nil else { return true }
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self.context).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                return UnsafeRawPointer(Unmanaged<FSEventsContext>.fromOpaque(info).retain().toOpaque())
            },
            release: { info in
                guard let info else { return }
                Unmanaged<FSEventsContext>.fromOpaque(info).release()
            },
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, ids in
            guard let info else { return }
            Unmanaged<FSEventsContext>.fromOpaque(info).takeUnretainedValue().receive(
                count: count,
                eventPaths: paths,
                flags: flags,
                ids: ids
            )
        }
        let flags = UInt32(
            kFSEventStreamCreateFlagFileEvents |
            (watchRoots ? kFSEventStreamCreateFlagWatchRoot : 0) |
            kFSEventStreamCreateFlagFullHistory |
            kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagNoDefer
        )
        let candidate: FSEventStreamRef?
        if self.context.volumeRelative {
            var volume = stat()
            guard stat("/", &volume) == 0 else { return false }
            candidate = FSEventStreamCreateRelativeToDevice(nil, callback, &context, volume.st_dev,
                                                            [""] as CFArray, sinceWhen, latency, flags)
        } else {
            candidate = FSEventStreamCreate(nil, callback, &context, paths as CFArray, sinceWhen, latency, flags)
        }
        guard let stream = candidate else { return false }
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return false
        }
        self.stream = stream
        if sinceWhen != UInt64(kFSEventStreamEventIdSinceNow) {
            // Drain events already queued when historical monitoring started,
            // including changes immediately preceding this launch.
            FSEventStreamFlushAsync(stream)
        }
        return true
    }

    func flushPendingEvents() {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        if let stream { FSEventStreamFlushAsync(stream) }
    }

    public func stop() {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    public var latestEventID: UInt64 {
        context.lock.lock()
        defer { context.lock.unlock() }
        return context.latestEventID
    }

    deinit {
        stop()
    }

    public static func currentEventID() -> UInt64 {
        FSEventsGetCurrentEventId()
    }

    public static func currentEventID(for root: String) -> UInt64 {
        guard PathRules.normalize(root) == "/" else { return currentEventID() }
        var volume = stat()
        guard stat("/", &volume) == 0 else { return 0 }
        // FSEvents takes seconds since 1970 here despite the CFAbsoluteTime type.
        return FSEventsGetLastEventIdForDeviceBeforeTime(volume.st_dev, Date().timeIntervalSince1970)
    }

    /// The device's FSEvents journal UUID. It can change independently of the file system's volume UUID.
    public static func volumeUUID(for path: String) -> String? {
        var status = stat()
        guard stat(path, &status) == 0, let uuid = FSEventsCopyUUIDForDevice(status.st_dev) else {
            return nil
        }
        return CFUUIDCreateString(nil, uuid) as String
    }
}
