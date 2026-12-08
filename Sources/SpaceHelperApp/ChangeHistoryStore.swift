import Foundation
import SpaceHelperCore

struct StoredChangeHistory: Codable, Sendable {
    var version = 1
    var activity: ActivityArchive?
    var rootSamples: [ChangeSample] = []
    var directorySamples: [String: [ChangeSample]] = [:]
}

enum ChangeHistoryStore {
    static func activityURL(for snapshot: URL) -> URL {
        snapshot.deletingPathExtension().appendingPathExtension("activity.json")
    }

    static func legacyURL(for snapshot: URL) -> URL {
        snapshot.deletingPathExtension().appendingPathExtension("history.json")
    }

    static func migrate(_ history: StoredChangeHistory, into activity: SpaceActivity, root: String) {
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

    static func load(from url: URL) -> StoredChangeHistory? {
        guard let data = try? Data(contentsOf: url),
              let history = try? JSONDecoder().decode(StoredChangeHistory.self, from: data),
              history.version == 1 else { return nil }
        return history
    }

    static func saveAsync(_ history: StoredChangeHistory, to url: URL) {
        writeQueue.async {
            try? write(history, to: url)
        }
    }

    static func saveSync(_ history: StoredChangeHistory, to url: URL) throws {
        try writeQueue.sync {
            try write(history, to: url)
        }
    }

    static func delete(at url: URL) {
        writeQueue.sync {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func write(_ history: StoredChangeHistory, to url: URL) throws {
        let data = try JSONEncoder().encode(history)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}
