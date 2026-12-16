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

    private static func read(_ url: URL, parts: HistoryParts) -> StoredChangeHistory? {
        let decoder = JSONDecoder()
        decoder.userInfo[.activityParts] = parts
        guard let data = try? Data(contentsOf: url),
              let history = try? decoder.decode(StoredChangeHistory.self, from: data),
              (1...2).contains(history.version) else { return nil }
        return history
    }

    package static func load(from url: URL) -> StoredChangeHistory? {
        writeQueue.sync {
            let parts = HistoryParts(url)
            guard var base = read(url, parts: parts) else { return nil }
            if let id = base.baseID, let original = base.activity,
               let recent = read(recentURL(for: url), parts: parts), recent.baseID == id,
               let merged = recent.activity?.addingClosedHours(from: original) {
                base.activity = merged
            }
            return base
        }
    }

    // Standalone export for legacy readers. Never overwrite a checkpoint.
    package static func exportJSON(from source: URL, to destination: URL) throws {
        guard var history = load(from: source) else { throw HistoryFormatError.invalidManifest }
        history.version = 1
        history.baseID = nil
        try JSONEncoder().encode(history).write(to: destination, options: .withoutOverwriting)
    }

    // Only accessed on writeQueue. A new session always establishes its own base.
    package final class Writer: @unchecked Sendable {
        package init() {}
        private var base: (url: URL, inode: ino_t, id: UUID, state: ActivityArchive.ClosedState, ids: Set<String>)?
        private var tail = Set<String>()

        package func save(_ archive: ActivityArchive, to url: URL, periodic: Bool) throws {
            try writeQueue.sync {
                let parts = HistoryParts(url)
                let recent = recentURL(for: url)
                var info = stat()
                if periodic, let base, base.url == url, archive.closedState == base.state,
                   lstat(url.path, &info) == 0, info.st_ino == base.inode {
                    try write(StoredChangeHistory(activity: archive.recentOnly(), baseID: base.id), to: recent, parts: parts)
                    parts.discardTail(tail.subtracting(parts.used).subtracting(base.ids))
                    tail = parts.used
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
            }
        }
    }

    package static func saveSync(_ history: StoredChangeHistory, to url: URL) throws {
        try writeQueue.sync {
            let parts = HistoryParts(url)
            try write(history, to: url, parts: parts)
            _ = unlink(recentURL(for: url).path)
            parts.discardObsolete(keeping: parts.used)
        }
    }

    package static func delete(at url: URL) {
        writeQueue.sync {
            _ = unlink(url.path)
            _ = unlink(recentURL(for: url).path)
            HistoryParts(url).discardObsolete(keeping: [])
        }
    }

    private static func write(_ history: StoredChangeHistory, to url: URL, parts: HistoryParts) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var document = history
        document.version = 2
        let encoder = JSONEncoder()
        encoder.userInfo[.activityParts] = parts
        let data = try encoder.encode(document)
        try data.write(to: url, options: .atomic)
    }
}
