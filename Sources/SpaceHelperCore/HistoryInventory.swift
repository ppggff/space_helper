import Foundation

/// The last-reference operation is deliberately stricter than best-effort
/// garbage collection. An unreadable directory must leave the removal queued.
extension ChangeHistoryStore {
    package struct Inventory {
        package var files = [URL]()
        var folders = [URL]()

        private func entries(_ folder: URL) throws -> [String] {
            var info = stat()
            guard lstat(folder.path, &info) == 0 else {
                if errno == ENOENT { return [] }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard info.st_mode & S_IFMT == S_IFDIR else { throw HistoryFormatError.unsafeDirectory }
            return try FileManager.default.contentsOfDirectory(atPath: folder.path)
        }

        private mutating func addPair(_ base: URL) throws {
            files += [base, recentURL(for: base)]
            let segments = segmentURL(for: base)
            for name in try entries(segments) where HistoryParts.isOwnedSegment(name) {
                files.append(segments.appendingPathComponent(name, isDirectory: false))
            }
            folders.append(segments)
        }

        package init(_ history: URL) throws {
            try addPair(history)
            let recovery = recoveryURL(for: history)
            var generations = Set<Int>()
            // A crash can leave just the .recent sidecar or parts directory.
            for name in try entries(recovery) {
                let number = name.prefix { $0.isNumber }
                guard let id = Int(number), id > 0, String(id) == number,
                      [".activity.json", ".activity.json.recent", ".activity.json.segments"]
                        .contains(String(name.dropFirst(number.count))) else { continue }
                generations.insert(id)
            }
            for id in generations {
                try addPair(recovery.appendingPathComponent("\(id).activity.json", isDirectory: false))
            }
            folders.append(recovery)
        }

        func remove() throws {
            for file in files {
                if unlink(file.path) != 0, errno != ENOENT { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            }
            for folder in folders {
                // Foreign files, if any, stay where they are.
                if rmdir(folder.path) != 0, errno != ENOENT, errno != ENOTEMPTY {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
    }
}
