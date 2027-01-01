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

    /// Marks an entry that `FSEventsWatcher` adds when its delivery check fails.
    /// Nothing after `eventID` is certain to have been delivered. The system
    /// does not use this bit.
    static let unconfirmedFlag: UInt32 = 1 << 31
    // Only meaningful on the synthetic unconfirmed entry. Never forwarded
    // to the ordinary event planner or persisted in the event journal.
    static let resumedFlag: UInt32 = 1 << 30
    var isUnconfirmed: Bool { flags & Self.unconfirmedFlag != 0 }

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

/// Bound for one registration only. A remount can reuse the path or device
/// number, so the controller separately validates the volume and journal UUIDs.
struct DeviceEventScope: Sendable {
    let device: dev_t
    let mount: String
    let relative: String

    static func resolve(root: String, identity: RootIdentity) -> Self? {
        var volume = statfs()
        guard statfs(root, &volume) == 0 else { return nil }
        let name = withUnsafeBytes(of: volume.f_mntonname) {
            String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8)
        }
        guard let mount = name, !mount.isEmpty, mount != "/", mount != StartupLayout.data,
              PathRules.contains(root, under: mount) else { return nil }
        return Self(device: identity.directory.deviceID, mount: mount,
                    relative: String(root.dropFirst(mount.count + 1)))
    }

    func archivedID() -> UInt64 {
        FSEventsGetLastEventIdForDeviceBeforeTime(device, Date().timeIntervalSince1970)
    }

    func absolutePath(_ path: String) -> String {
        // The registration is relative, but modern macOS also delivers
        // absolute paths. Let the normal root filter reject unrelated ones.
        if path.isEmpty || path == "/" { return mount }
        return path.hasPrefix("/") ? path : mount + "/" + path
    }
}

private final class FSEventsContext {
    let handler: ([FileSystemEvent]) -> Void
    let lock = NSLock()
    var latestEventID: UInt64
    var deviceScope: DeviceEventScope?
    let volumeRelative: Bool
    let aliases: [(physical: String, requested: String)]
    var check: DeliveryCheck?
    var checkedFile = ""
    /// Set when the stream covers this folder only for the check.
    var checkFolder: String?
    var isReplaying = false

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
        var historyDone = false
        lock.lock()
        for index in 0..<count {
            guard let path = paths[index] as? String else { continue }
            // HistoryDone is a barrier, not evidence of another file change.
            let barrier = flags[index] & UInt32(kFSEventStreamEventFlagHistoryDone) != 0
            let eventID = deviceScope != nil && barrier ? latestEventID : ids[index]
            latestEventID = max(latestEventID, eventID)
            var absolute = path
            if let deviceScope {
                absolute = deviceScope.absolutePath(path)
            } else if volumeRelative {
                absolute = StartupLayout.deviceEvent(path.hasPrefix("/") ? path : "/" + path)
            }
            if let check {
                if absolute == checkedFile {
                    check.received(ids[index])
                    continue
                }
                if let checkFolder, PathRules.contains(absolute, under: checkFolder) { continue }
                if flags[index] & UInt32(kFSEventStreamEventFlagHistoryDone) != 0 { historyDone = true }
            }
            if !aliases.isEmpty {
                let physical = PathRules.canonicalEventPath(absolute, under: "/")
                if let alias = aliases.first(where: { PathRules.contains(physical, under: $0.physical) }) {
                    absolute = alias.requested + physical.dropFirst(alias.physical.count)
                }
            }
            events.append(FileSystemEvent(path: absolute, flags: flags[index], eventID: eventID))
        }
        if isReplaying {
            isReplaying = !historyDone
            check?.receivedHistory(done: historyDone)
        }
        lock.unlock()
        guard !events.isEmpty else { return }
        handler(events)
    }
}

protocol FileSystemWatching: AnyObject {
    func start() -> Bool
    func stop()
    func flushPendingEvents()
    var latestEventID: UInt64 { get }
    /// Call before `start`. Returns false when the stream cannot be checked.
    func checkDelivery(with file: URL) -> Bool
}

extension FileSystemWatching {
    func checkDelivery(with file: URL) -> Bool { false }
}

public final class FSEventsWatcher: FileSystemWatching {
    public static let defaultLatency: CFTimeInterval = 0.2

    private let paths: [String]
    private let sinceWhen: UInt64
    private let latency: CFTimeInterval
    private let context: FSEventsContext
    // The service drops events when a client falls behind. This queue only
    // copies them out, so it must keep running while the CPU is saturated.
    private let queue = DispatchQueue(label: "space-helper.fsevents", qos: .userInitiated)
    private let lifecycleLock = NSLock()
    private var stream: FSEventStreamRef?
    var deliveryPolicy = DeliveryCheck.Policy()

    public init(
        paths: [String],
        sinceWhen: UInt64 = UInt64(kFSEventStreamEventIdSinceNow),
        latency: CFTimeInterval = FSEventsWatcher.defaultLatency,
        handler: @escaping ([FileSystemEvent]) -> Void
    ) {
        // Subscribe to the actual directory even when a component such as
        // /var or /tmp is a symlink. Keep the requested spelling in the index.
        self.paths = paths.map { path in
            guard path != "/", let resolved = realpath(path, nil) else { return path }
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

    convenience init(root: String, scope: DeviceEventScope, sinceWhen: UInt64, latency: CFTimeInterval,
                     handler: @escaping ([FileSystemEvent]) -> Void) {
        self.init(paths: [root], sinceWhen: sinceWhen, latency: latency, handler: handler)
        context.deviceScope = scope
    }

    /// Touches `file` regularly while the stream is open and expects its event.
    /// The folder of the file has to exist. When the stream was disconnected it
    /// is opened again and reports `UserDropped` after the unconfirmed entry.
    /// A lone entry marks a missed probe or the first confirmation after one.
    func checkDelivery(with file: URL) -> Bool {
        // A startup-volume probe cannot confirm a different device. Never
        // compensate by creating a periodic probe on the external disk.
        guard context.deviceScope == nil else { return false }
        let folder = file.deletingLastPathComponent()
        guard let resolved = realpath(folder.path, nil) else { return false }
        defer { free(resolved) }
        let physical = String(cString: resolved)
        // A stream of the startup disk has no events of other disks.
        guard !context.volumeRelative || StartupLayout.isOnStartupDisk(physical) else { return false }
        context.checkedFile = physical + "/" + file.lastPathComponent
        if !paths.contains(where: { PathRules.contains(physical, under: $0) }) { context.checkFolder = physical }
        context.check = DeliveryCheck(file: context.checkedFile, policy: deliveryPolicy,
                                      journalID: { [root = paths[0]] in Self.volumeUUID(for: root) }) { [weak self] finding, confirmed in
            self?.deliveryFailed(finding, confirmed: confirmed) ?? true
        }
        return true
    }

    private func deliveryFailed(_ finding: DeliveryCheck.Finding, confirmed: UInt64) -> Bool {
        let marker = FileSystemEvent.unconfirmedFlag | (finding == .resumed ? FileSystemEvent.resumedFlag : 0)
        var events = [FileSystemEvent(path: "/", flags: marker, eventID: confirmed)]
        if finding == .disconnected {
            guard reopen() else { return false }
            // The new stream delivers everything after this ID.
            events.append(FileSystemEvent(path: "/", flags: UInt32(kFSEventStreamEventFlagUserDropped
                | kFSEventStreamEventFlagMustScanSubDirs), eventID: FSEventsGetCurrentEventId()))
        }
        context.handler(events)
        return true
    }

    private func reopen() -> Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        guard let old = stream, let new = open(sinceWhen: UInt64(kFSEventStreamEventIdSinceNow)) else { return false }
        stream = new
        close(old)
        context.lock.withLock { context.isReplaying = false }
        return true
    }

    public func start() -> Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        guard stream == nil else { return true }
        // Before any event can arrive.
        if sinceWhen != UInt64(kFSEventStreamEventIdSinceNow), let check = context.check {
            context.isReplaying = true
            check.start(history: sinceWhen)
        }
        guard let stream = open(sinceWhen: sinceWhen) else {
            context.check?.stop()
            return false
        }
        self.stream = stream
        if sinceWhen != UInt64(kFSEventStreamEventIdSinceNow) {
            // Drain events already queued when historical monitoring started,
            // including changes immediately preceding this launch.
            FSEventStreamFlushAsync(stream)
        } else {
            context.check?.start()
        }
        return true
    }

    private func open(sinceWhen: UInt64) -> FSEventStreamRef? {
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
            kFSEventStreamCreateFlagWatchRoot |
            kFSEventStreamCreateFlagFullHistory |
            kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagNoDefer
        )
        let candidate: FSEventStreamRef?
        if let scope = self.context.deviceScope {
            var status = stat()
            guard stat(paths[0], &status) == 0, status.st_dev == scope.device else { return nil }
            candidate = FSEventStreamCreateRelativeToDevice(nil, callback, &context, scope.device,
                                                            [scope.relative] as CFArray, sinceWhen, latency, flags)
        } else if self.context.volumeRelative {
            var volume = stat()
            guard stat("/", &volume) == 0 else { return nil }
            candidate = FSEventStreamCreateRelativeToDevice(nil, callback, &context, volume.st_dev,
                                                            [""] as CFArray, sinceWhen, latency, flags)
        } else {
            let watched = paths + (self.context.checkFolder.map { [$0] } ?? [])
            candidate = FSEventStreamCreate(nil, callback, &context, watched as CFArray, sinceWhen, latency, flags)
        }
        guard let stream = candidate else { return nil }
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        return stream
    }

    private func close(_ stream: FSEventStreamRef) {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    /// Leaves the watcher unaware that its stream is gone, as a restart of the
    /// system's event service can.
    func disconnectForTesting() {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        if let stream { FSEventStreamStop(stream) }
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
        context.check?.stop()
        close(stream)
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
