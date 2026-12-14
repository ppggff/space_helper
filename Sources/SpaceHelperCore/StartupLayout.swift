import Foundation

/// The Data mount is a real tree. Only its firmlink destinations already
/// have a logical entry in the startup namespace.
package enum StartupLayout {
    package static let data = "/System/Volumes/Data"
    static let links: [String: String] = {
        guard let text = try? String(contentsOfFile: "/usr/share/firmlinks", encoding: .utf8) else { return [:] }
        return parse(text)
    }()

    static func parse(_ text: String) -> [String: String] {
        var result = [String: String]()
        for line in text.split(whereSeparator: \.isNewline) where !line.hasPrefix("#") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: true)
            guard fields.count == 2, fields[0].hasPrefix("/"), fields[0] != "/",
                  !fields[1].hasPrefix("/"), !fields[1].isEmpty else { return [:] }
            let source = String(fields[0]), target = data + "/" + fields[1]
            guard PathRules.normalize(source) == source, PathRules.normalize(target) == target,
                  result.updateValue(source, forKey: target) == nil else { return [:] }
        }
        return result
    }

    // If the mapping cannot be read, retain the previous conservative behavior.
    package static let duplicateRoots: Set<String> = links.isEmpty ? [data] : Set(links.keys)
    static let duplicateParents = Set(duplicateRoots.compactMap(PathRules.parent(of:)))

    static func logical(_ path: String) -> String {
        guard path.hasPrefix(data + "/") else { return path }
        var cursor = path
        while cursor.count > data.count {
            if let source = links[cursor] { return source + path.dropFirst(cursor.count) }
            guard let parent = PathRules.parentOfNormalizedPath(cursor) else { break }
            cursor = parent
        }
        return path
    }

    // A device stream can omit the mount prefix. Top-level names absent
    // from the sealed root belong to Data, including newly created names
    // and deletions for which a stat would already fail.
    private static let startupNames = (try? FileManager.default.contentsOfDirectory(atPath: "/")).map(Set.init)
    static func deviceEvent(_ path: String) -> String {
        guard path != "/", let startupNames,
              let first = path.dropFirst().split(separator: "/", maxSplits: 1).first,
              !startupNames.contains(String(first)) else { return path }
        return data + path
    }
}
