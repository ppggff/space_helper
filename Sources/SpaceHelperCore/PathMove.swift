import Foundation

/// The same folder under another path, after its disk was mounted elsewhere.
package struct PathMove: Equatable, Sendable {
    package let from: String
    package let to: String

    package init(from: String, to: String) {
        self.from = from
        self.to = to
    }

    /// Returns a path outside the folder as it is.
    package func callAsFunction(_ path: String) -> String {
        guard from != "/" else { return path == "/" ? to : to + path }
        // A stored history can hold millions of paths.
        let bytes = path.utf8, prefix = from.utf8
        guard bytes.count >= prefix.count, bytes.starts(with: prefix) else {
            // An accented letter has several spellings, which count as the same path elsewhere too.
            guard !prefix.allSatisfy({ $0 < 128 }), PathRules.contains(path, under: from) else { return path }
            let below = path.dropFirst(from.count)
            return to == "/" ? (below.isEmpty ? to : String(below)) : to + below
        }
        let below = bytes.dropFirst(prefix.count)
        guard let separator = below.first else { return to }
        guard separator == 47 else { return path }
        return to == "/" ? String(decoding: below, as: UTF8.self) : to + String(decoding: below, as: UTF8.self)
    }

    package func keys<Value>(_ values: [String: Value]) -> [String: Value] {
        Dictionary(values.map { (self($0.key), $0.value) }) { first, _ in first }
    }

    package func paths(_ paths: Set<String>) -> Set<String> { Set(paths.map(callAsFunction)) }
}
