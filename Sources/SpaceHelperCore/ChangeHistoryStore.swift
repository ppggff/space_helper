import Foundation

package struct ChangeSample: Codable, Sendable {
    package let date: Date
    package let allocatedSize: Int64
    package let directories: [String: Int64]

    package init(date: Date, allocatedSize: Int64, directories: [String: Int64]) {
        self.date = date
        self.allocatedSize = allocatedSize
        self.directories = directories
    }
}

package struct StoredChangeHistory: Codable, Sendable {
    package var version = 1
    package var activity: ActivityArchive?
    package var baseID: UUID?
    package var rootSamples: [ChangeSample] = []
    package var directorySamples: [String: [ChangeSample]] = [:]

    package init(activity: ActivityArchive? = nil, baseID: UUID? = nil, rootSamples: [ChangeSample] = [],
                 directorySamples: [String: [ChangeSample]] = [:]) {
        self.activity = activity
        self.baseID = baseID
        self.rootSamples = rootSamples
        self.directorySamples = directorySamples
    }
}

package enum ChangeHistoryStore {
    package static func activityURL(for snapshot: URL) -> URL {
        snapshot.deletingPathExtension().appendingPathExtension("activity.json")
    }

    package static func recentURL(for history: URL) -> URL {
        history.appendingPathExtension("recent")
    }

    package static func segmentURL(for history: URL) -> URL {
        HistoryParts(history).directory
    }

    package static func legacyURL(for snapshot: URL) -> URL {
        snapshot.deletingPathExtension().appendingPathExtension("history.json")
    }

    package static func migrate(_ history: StoredChangeHistory, into activity: SpaceActivity, root: String) {
        let tracked = Set(history.directorySamples.keys).union([root])
        func importSamples(_ samples: [ChangeSample], parent: String, includeParent: Bool) {
            var previous: Int64?
            var children: [String: Int64] = [:]
            for sample in samples {
                if let previous, includeParent {
                    activity.importLegacy(path: parent, delta: sample.allocatedSize - previous, date: sample.date)
                }
                for (path, bytes) in sample.directories {
                    if !tracked.contains(path), let old = children[path] {
                        activity.importLegacy(path: path, delta: max(0, bytes) - old, date: sample.date)
                    }
                    children[path] = bytes < 0 ? nil : bytes
                }
                previous = sample.allocatedSize
            }
        }
        importSamples(history.rootSamples, parent: root, includeParent: true)
        for (path, samples) in history.directorySamples {
            importSamples(samples, parent: path, includeParent: path != root)
        }
    }

    private static let writeQueue = DispatchQueue(label: "com.spacehelper.change-history")

    package static func recoveryURL(for history: URL) -> URL {
        history.appendingPathExtension("recovery")
    }

    package enum ReadIssue: String, Sendable {
        case damaged, unsupported, unavailable
    }

    private enum Document {
        case missing, readable(StoredChangeHistory), blocked(ReadIssue)
    }

    private static func read(_ url: URL, parts: HistoryParts) -> Document {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch {
            let failure = error as NSError
            if failure.domain == NSCocoaErrorDomain && failure.code == NSFileReadNoSuchFileError {
                // An existing symlink or unreadable entry is not an empty history.
                var info = stat()
                if lstat(url.path, &info) != 0, errno == ENOENT { return .missing }
            }
            return .blocked(.unavailable)
        }
        struct Header: Decodable { let version: Int }
        let decoder = JSONDecoder()
        guard !data.isEmpty else { return .blocked(.damaged) }
        // Read the version without decoding large legacy JSON twice. If the
        // complete decode fails, the header distinguishes newer formats.
        decoder.userInfo[.activityParts] = parts
        do {
            let history = try decoder.decode(StoredChangeHistory.self, from: data)
            return (1...2).contains(history.version) ? .readable(history) : .blocked(.unsupported)
        } catch HistoryFormatError.unsafeDirectory {
            return .blocked(.unavailable)
        } catch let error as POSIXError where error.code == .EACCES || error.code == .EPERM {
            return .blocked(.unavailable)
        } catch let error as CocoaError where error.code == .fileReadNoPermission {
            return .blocked(.unavailable)
        } catch {}
        if let header = try? JSONDecoder().decode(Header.self, from: data), !(1...2).contains(header.version) {
            return .blocked(.unsupported)
        }
        return .blocked(.damaged)
    }

    private struct Opened {
        var history: StoredChangeHistory?
        var destination: URL?
        var issue: ReadIssue?
    }

    private static func open(_ url: URL, temporaryDirectory: URL? = nil) -> Opened {
        var result = Opened(destination: url)
        func inspect(_ candidate: URL) -> Bool {
            let parts = HistoryParts(candidate, temporaryDirectory: temporaryDirectory)
            switch read(candidate, parts: parts) {
            case .missing:
                // A leftover recent file is also evidence to preserve.
                if case .missing = read(recentURL(for: candidate), parts: parts) { return false }
                result.issue = .damaged
            case let .blocked(issue):
                result.issue = issue
            case var .readable(base):
                if let id = base.baseID, let original = base.activity {
                    switch read(recentURL(for: candidate), parts: parts) {
                    case let .readable(recent) where recent.baseID == id:
                        if let merged = recent.activity?.addingClosedHours(from: original) { base.activity = merged }
                        else { result.issue = .damaged }
                    case let .blocked(issue): result.issue = issue
                    default: break // Stale tail from a different base.
                    }
                }
                result.history = base
            }
            return true
        }
        _ = inspect(url)
        let recovery = recoveryURL(for: url)
        var info = stat()
        if lstat(recovery.path, &info) != 0 {
            if errno == ENOENT {
                if result.issue != nil { result.destination = recovery.appendingPathComponent("1.activity.json") }
            } else {
                result.issue = .unavailable
                result.destination = nil
            }
            return result
        }
        guard info.st_mode & S_IFMT == S_IFDIR,
              let files = try? FileManager.default.contentsOfDirectory(at: recovery, includingPropertiesForKeys: nil) else {
            result.issue = .unavailable
            result.destination = nil
            return result
        }
        let generations = files.compactMap { file -> Int? in
            let name = file.lastPathComponent
            let suffixes = [".activity.json", ".activity.json.recent"]
            guard let suffix = suffixes.first(where: { name.hasSuffix($0) }),
                  let number = Int(name.dropLast(suffix.count)), number > 0, number < Int.max else { return nil }
            return number
        }
        for generation in Set(generations).sorted() {
            let candidate = recovery.appendingPathComponent("\(generation).activity.json")
            result.issue = nil
            if inspect(candidate), result.issue == nil { result.destination = candidate }
        }
        if result.issue != nil {
            result.destination = recovery.appendingPathComponent("\((generations.max() ?? 0) + 1).activity.json")
        }
        return result
    }

    package static func load(from url: URL) -> StoredChangeHistory? {
        writeQueue.sync { open(url).history }
    }

    // Standalone export for legacy readers. Never overwrite a checkpoint.
    package static func exportJSON(from source: URL, to destination: URL) throws {
        guard var history = load(from: source) else { throw HistoryFormatError.invalidManifest }
        history.version = 1
        history.baseID = nil
        try JSONEncoder().encode(history).write(to: destination, options: .withoutOverwriting)
    }

    package struct IndexHistory: Sendable {
        let url: URL
        let writer: Writer
        let scope: [String]
        let volume: String?

        package init(url: URL, writer: Writer, scope: [String], volume: String?) {
            self.url = url
            self.writer = writer
            self.scope = scope
            self.volume = volume
        }

        func protect(_ archive: ActivityArchive) throws {
            try writer.save(archive, to: url, periodic: true, requiredForIndex: true)
        }
    }

    // Only accessed on writeQueue. A new session always establishes its own base.
    package final class Writer: @unchecked Sendable {
        private let space: CheckpointSpace
        private let temporaryDirectory: URL?

        package init(space: CheckpointSpace = .system, temporaryDirectory: URL? = FileManager.default.temporaryDirectory) {
            self.space = space
            self.temporaryDirectory = temporaryDirectory
        }
        private var base: (url: URL, inode: ino_t, id: UUID, state: ActivityArchive.ClosedState, ids: Set<String>)?
        private var tail = Set<String>()
        private var route: (source: URL, destination: URL?)?
        private var lastSavedOrder: UInt64?
        private let epochLock = NSLock()
        private var historyStarted: Date?
        private var generation: UInt64 = 0

        package var currentGeneration: UInt64 { epochLock.withLock { generation } }

        package func prepare(_ url: URL) -> (history: StoredChangeHistory?, issue: ReadIssue?) {
            writeQueue.sync {
                let result = open(url, temporaryDirectory: temporaryDirectory)
                route = (url, result.destination)
                return (result.history, result.issue)
            }
        }

        package func clear(_ url: URL, starting: Date, legacy: URL? = nil) {
            epochLock.withLock {
                historyStarted = starting
                generation &+= 1
            }
            writeQueue.async { [self] in
                lastSavedOrder = nil
                base = nil
                tail.removeAll()
                route = nil
                remove(url)
                if let legacy { remove(legacy) }
            }
        }

        private func belongsToCurrentHistory(_ archive: ActivityArchive, expectedGeneration: UInt64?) -> Bool {
            epochLock.withLock {
                (expectedGeneration == nil || expectedGeneration == generation) &&
                    (historyStarted.map { archive.began >= $0 } ?? true)
            }
        }

        package func save(_ archive: ActivityArchive, to source: URL, periodic: Bool,
                          requiredForIndex: Bool = false, expectedGeneration: UInt64? = nil) throws {
            try writeQueue.sync {
                // A delayed periodic write must not replace the write-ahead
                // history for a newer index checkpoint or resurrect cleared data.
                if !belongsToCurrentHistory(archive, expectedGeneration: expectedGeneration) {
                    if requiredForIndex { throw CancellationError() }
                    return
                }
                if let lastSavedOrder, let order = archive.writeOrder, order < lastSavedOrder { return }
                if route?.source != source || route?.destination == nil {
                    route = (source, open(source).destination)
                }
                guard let url = route?.destination else { throw HistoryFormatError.unsafeDirectory }
                let parts = HistoryParts(url, space: space, temporaryDirectory: temporaryDirectory)
                let recent = recentURL(for: url)
                var info = stat()
                if periodic, let base, base.url == url, archive.closedState == base.state,
                   lstat(url.path, &info) == 0, info.st_ino == base.inode {
                    try write(StoredChangeHistory(activity: archive.recentOnly(), baseID: base.id), to: recent, parts: parts)
                    parts.discardTail(tail.subtracting(parts.used).subtracting(base.ids))
                    tail = parts.used
                    lastSavedOrder = archive.writeOrder
                    if requiredForIndex, !belongsToCurrentHistory(archive, expectedGeneration: expectedGeneration) {
                        throw CancellationError()
                    }
                    return
                }
                let id = periodic && archive.hasClosedHours ? UUID() : nil
                try write(StoredChangeHistory(activity: archive, baseID: id), to: url, parts: parts)
                base = nil
                if let id, lstat(url.path, &info) == 0 {
                    base = (url, info.st_ino, id, archive.closedState, parts.used)
                }
                tail.removeAll()
                // A crash before cleanup is safe. The new base cannot match the old sidecar.
                _ = unlink(recent.path)
                parts.discardObsolete(keeping: parts.used)
                if periodic { parts.releaseClosedBytes(in: archive) }
                lastSavedOrder = archive.writeOrder
                if requiredForIndex, !belongsToCurrentHistory(archive, expectedGeneration: expectedGeneration) {
                    throw CancellationError()
                }
            }
        }
    }

    package static func saveSync(_ history: StoredChangeHistory, to source: URL) throws {
        try writeQueue.sync {
            guard let url = open(source).destination else { throw HistoryFormatError.unsafeDirectory }
            let parts = HistoryParts(url)
            try write(history, to: url, parts: parts)
            _ = unlink(recentURL(for: url).path)
            parts.discardObsolete(keeping: parts.used)
        }
    }

    package static func removeOwnedHistory(at url: URL) throws {
        try writeQueue.sync { try Inventory(url).remove() }
    }

    package static func delete(at url: URL) {
        writeQueue.sync { remove(url) }
    }

    private static func remove(_ url: URL) {
        func removePair(_ base: URL) {
            _ = unlink(base.path)
            _ = unlink(recentURL(for: base).path)
            HistoryParts(base).discardObsolete(keeping: [])
        }
        removePair(url)
        let recovery = recoveryURL(for: url)
        var info = stat()
        if lstat(recovery.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
           let contents = try? FileManager.default.contentsOfDirectory(at: recovery, includingPropertiesForKeys: nil) {
            for base in contents where base.lastPathComponent.hasSuffix(".activity.json") {
                if Int(base.lastPathComponent.dropLast(".activity.json".count)) != nil { removePair(base) }
            }
            _ = rmdir(recovery.path)
        }
    }

    private static func write(_ history: StoredChangeHistory, to url: URL, parts: HistoryParts) throws {
        let parent = url.deletingLastPathComponent()
        if parent.pathExtension == "recovery" {
            var info = stat()
            if lstat(parent.path, &info) != 0, errno == ENOENT {
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
            }
            guard lstat(parent.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
                throw HistoryFormatError.unsafeDirectory
            }
        } else {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        try parts.space.check(url)
        var document = history
        document.version = 2
        let encoder = JSONEncoder()
        encoder.userInfo[.activityParts] = parts
        let data = try encoder.encode(document)
        try parts.synchronizeParts()
        try parts.space.check(url, bytes: Int64(data.count))
        try data.write(to: url, options: .atomic)
        try HistoryParts.synchronizeFile(url)
        try HistoryParts.synchronizeDirectory(parent)
        if parent.pathExtension == "recovery" {
            try HistoryParts.synchronizeDirectory(parent.deletingLastPathComponent())
        }
    }
}
