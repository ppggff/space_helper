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

    private static func read(_ url: URL) -> StoredChangeHistory? {
        guard let data = try? Data(contentsOf: url),
              let history = try? JSONDecoder().decode(StoredChangeHistory.self, from: data),
              history.version == 1 else { return nil }
        return history
    }

    package static func load(from url: URL) -> StoredChangeHistory? {
        writeQueue.sync {
            guard var base = read(url) else { return nil }
            if let id = base.baseID, let original = base.activity,
               let recent = read(recentURL(for: url)), recent.baseID == id,
               let merged = recent.activity?.addingClosedHours(from: original) {
                base.activity = merged
            }
            return base
        }
    }

    // Only accessed on writeQueue. A new session always establishes its own base.
    package final class Writer: @unchecked Sendable {
        package init() {}
        private var base: (id: UUID, hour: Int)?

        package func save(_ archive: ActivityArchive, to url: URL, periodic: Bool) throws {
            try writeQueue.sync {
                let recent = recentURL(for: url)
                if periodic, let base, archive.hour == base.hour, FileManager.default.fileExists(atPath: url.path) {
                    try write(StoredChangeHistory(activity: archive.recentOnly(), baseID: base.id), to: recent)
                    return
                }
                let id = periodic && archive.hasClosedHours ? UUID() : nil
                try write(StoredChangeHistory(activity: archive, baseID: id), to: url)
                base = id.map { ($0, archive.hour) }
                // A crash before cleanup is safe. The new base cannot match the old sidecar.
                try? FileManager.default.removeItem(at: recent)
            }
        }
    }

    package static func saveSync(_ history: StoredChangeHistory, to url: URL) throws {
        try writeQueue.sync {
            try write(history, to: url)
        }
    }

    package static func delete(at url: URL) {
        writeQueue.sync {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: recentURL(for: url))
        }
    }

    private static func write(_ history: StoredChangeHistory, to url: URL) throws {
        let data = try JSONEncoder().encode(history)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}
