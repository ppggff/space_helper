import Foundation

/// The Data mount is a real tree. Only its firmlink destinations already
/// have a logical entry in the startup namespace.
package enum StartupLayout {
    package static let data = "/System/Volumes/Data"

    static func isOnStartupDisk(_ path: String) -> Bool {
        var file = stat(), disk = stat()
        guard stat(path, &file) == 0 else { return false }
        return ["/", data].contains { stat($0, &disk) == 0 && disk.st_dev == file.st_dev }
    }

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

    // Most startup-volume bursts are under identity firmlinks such as
    // /private and /Users. Avoid rebuilding every ancestor on the stream
    // callback queue. Never bypass a more specific mapping.
    private static let identityRoots: Set<Substring> = {
        var roots = Set<Substring>()
        for (physical, visible) in links where physical == data + visible {
            let component = visible.dropFirst()
            guard !component.contains("/"), !links.keys.contains(where: { $0.hasPrefix(physical + "/") }) else { continue }
            roots.insert(component)
        }
        return roots
    }()

    // The stream is relative to the writable startup device. Shared ancestors
    // such as /usr do not imply that every descendant has a visible firmlink.
    static func deviceEvent(_ path: String) -> String {
        guard path != "/", !links.isEmpty, !PathRules.contains(path, under: data) else { return path }
        if path.first == "/", identityRoots.contains(path.dropFirst().prefix(while: { $0 != "/" })) { return path }
        return logical(data + path)
    }
}
