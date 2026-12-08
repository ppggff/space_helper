import Foundation

public struct FileSearchHighlight: Equatable, Sendable {
    public struct Segment: Equatable, Sendable {
        public let range: Range<Int>
        public let termIndex: Int
    }

    public let nameSegments: [Segment]
    public let parentPath: String
    public let parentSegments: [Segment]

    public var nameRanges: [Range<Int>] { Self.ranges(in: nameSegments) }
    public var parentRanges: [Range<Int>] { Self.ranges(in: parentSegments) }

    private static func ranges(in segments: [Segment]) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        for segment in segments {
            if let last = ranges.last, last.upperBound == segment.range.lowerBound {
                ranges[ranges.count - 1] = last.lowerBound..<segment.range.upperBound
            } else { ranges.append(segment.range) }
        }
        return ranges
    }
}

/// A window query. Whitespace combines terms, quotes preserve whitespace, and
/// slashes separate ordered path components. All matching is case-insensitive.
public struct FileSearchQuery: Sendable {
    struct Term: Sendable {
        let text: String
        let fuzzy: Bool
        let index: Int
        let ascii: [UInt8]?
        let scalars: [Unicode.Scalar]

        init(_ text: String, fuzzy: Bool, index: Int) {
            self.text = text
            self.fuzzy = fuzzy
            self.index = index
            ascii = text.utf8.allSatisfy { $0 < 128 } ? text.utf8.map(IndexStore.asciiLower) : nil
            scalars = ascii == nil && fuzzy ? Array(IndexStore.foldedScalars(text)) : []
        }

        func matches(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
            if let ascii {
                if fuzzy { return IndexStore.containsInOrder(bytes.lazy.map(IndexStore.asciiLower), query: ascii) }
                return IndexStore.containsASCIIFolded(bytes, query: ascii)
            }
            return matches(String(decoding: bytes, as: UTF8.self))
        }

        func matches(_ name: String) -> Bool {
            guard let ascii else {
                if fuzzy { return IndexStore.containsInOrder(IndexStore.foldedScalars(name), query: scalars) }
                return name.range(of: text, options: .caseInsensitive) != nil
            }
            if fuzzy { return IndexStore.containsInOrder(name.utf8.lazy.map(IndexStore.asciiLower), query: ascii) }
            return name.utf8.withContiguousStorageIfAvailable { IndexStore.containsASCIIFolded($0, query: ascii) }
                ?? Array(name.utf8).withUnsafeBufferPointer { IndexStore.containsASCIIFolded($0, query: ascii) }
        }

        func highlights(in name: String) -> [Range<Int>] {
            if !fuzzy, ascii == nil {
                guard let found = name.range(of: text, options: .caseInsensitive) else { return [] }
                let range = (name as NSString).rangeOfComposedCharacterSequences(for: NSRange(found, in: name))
                return [range.location..<(range.location + range.length)]
            }

            var letters: [Unicode.Scalar] = []
            var classes: [FzfMatch.CharacterClass] = []
            var ranges: [Range<Int>] = []
            var offset = 0
            for character in name {
                let source = String(character)
                let end = offset + source.utf16.count
                if ascii != nil {
                    for scalar in source.unicodeScalars {
                        letters.append(scalar.isASCII ? Unicode.Scalar(IndexStore.asciiLower(UInt8(scalar.value))) : scalar)
                        classes.append(FzfMatch.CharacterClass(scalar))
                        ranges.append(offset..<end)
                    }
                } else {
                    let kind = source.unicodeScalars.first.map(FzfMatch.CharacterClass.init) ?? .nonWord
                    for scalar in IndexStore.foldedScalars(source) {
                        letters.append(scalar)
                        classes.append(kind)
                        ranges.append(offset..<end)
                    }
                }
                offset = end
            }
            let needle = ascii?.map(Unicode.Scalar.init) ?? scalars
            if fuzzy {
                return FzfMatch.positions(in: letters, classes: classes, query: needle).map { ranges[$0] }
            }
            guard needle.count <= letters.count,
                  let first = (0...(letters.count - needle.count)).first(where: {
                      letters[$0..<($0 + needle.count)].elementsEqual(needle)
                  }) else { return [] }
            return [ranges[first].lowerBound..<ranges[first + needle.count - 1].upperBound]
        }
    }

    private struct PathClause: Sendable {
        let directories: [Term]
        let name: Term?

        // The nearest usable ancestor leaves the most room for earlier components.
        func locations(in ancestors: [String]) -> [Int]? {
            var end = ancestors.count
            var locations: [Int] = []
            for term in directories.reversed() {
                guard let index = ancestors[..<end].lastIndex(where: term.matches) else { return nil }
                locations.append(index)
                end = index
            }
            return locations.reversed()
        }
    }

    struct ParentMatches {
        let pathsMatch: Bool
        let words: [Bool]
    }

    let text: String
    let fuzzy: Bool
    private let words: [Term]
    private let paths: [PathClause]
    var singleName: Term? { paths.isEmpty && words.count == 1 ? words.first : nil }
    var isEmpty: Bool { words.isEmpty && paths.isEmpty }
    var directorySeed: Term? { paths.lazy.flatMap(\.directories).max { $0.text.utf8.count < $1.text.utf8.count } }
    var isSingleDirectoryTerm: Bool {
        words.isEmpty && paths.count == 1 && paths[0].directories.count == 1 && paths[0].name == nil
    }
    // Every hit must match one of these in its name. A directory-only query has no seed.
    var nameSeeds: [Term] {
        if let required = paths.compactMap(\.name).max(by: { $0.text.utf8.count < $1.text.utf8.count }) {
            return [required]
        }
        var seen: Set<Data> = []
        return words.filter { term in
            var key = Data([term.fuzzy ? 1 : 0])
            key.append(contentsOf: term.text.utf8)
            return seen.insert(key).inserted
        }
    }

    public init(_ text: String, fuzzy: Bool = false) {
        self.text = text
        self.fuzzy = fuzzy
        var words: [Term] = []
        var paths: [PathClause] = []
        var directories: [Term] = []
        var part = ""
        var quoted = false
        var literal = false
        var exactPrefix = false
        var termIndices: [String: Int] = [:]

        func takePart() -> Term? {
            let value = part.isEmpty && exactPrefix && !literal ? "=" : part
            defer {
                part = ""
                literal = false
                exactPrefix = false
            }
            guard !value.isEmpty else { return nil }
            let key = String(IndexStore.foldedScalars(value))
            let index = termIndices[key] ?? termIndices.count
            termIndices[key] = index
            return Term(value, fuzzy: fuzzy && !literal && !exactPrefix, index: index)
        }

        func finishClause() {
            let term = takePart()
            if !directories.isEmpty { paths.append(PathClause(directories: directories, name: term)) }
            else if let term { words.append(term) }
            directories.removeAll(keepingCapacity: true)
        }

        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            text.formIndex(after: &index)
            if character == "\\", index < text.endIndex, text[index] == "\"" || text[index] == "\\" {
                part.append(text[index])
                text.formIndex(after: &index)
            } else if character == "\"" {
                quoted.toggle()
                literal = true
            } else if quoted {
                part.append(character)
            } else if character == "/" {
                if let directory = takePart() { directories.append(directory) }
            } else if character.isWhitespace {
                finishClause()
            } else if character == "=", fuzzy, part.isEmpty, !exactPrefix, !literal {
                exactPrefix = true
            } else {
                part.append(character)
            }
        }
        finishClause()
        self.words = words
        self.paths = paths
    }

    func parentMatches(_ ancestors: [String]) -> ParentMatches {
        let fits = paths.allSatisfy { $0.locations(in: ancestors) != nil }
        return ParentMatches(pathsMatch: fits, words: fits ? words.map { term in ancestors.contains(where: term.matches) } : [])
    }

    func matches(name: UnsafeBufferPointer<UInt8>, parent: () -> ParentMatches) -> Bool {
        var hasNameMatch = false
        for path in paths {
            guard let term = path.name else { continue }
            guard term.matches(name) else { return false }
            hasNameMatch = true
        }
        var parentMatches: ParentMatches?
        if !paths.isEmpty {
            let matches = parent()
            guard matches.pathsMatch else { return false }
            parentMatches = matches
        }
        for (index, term) in words.enumerated() {
            if term.matches(name) { hasNameMatch = true }
            else {
                if parentMatches == nil { parentMatches = parent() }
                guard parentMatches!.words[index] else { return false }
            }
        }
        return words.isEmpty || hasNameMatch
    }

    func matchesInsertedPath(_ path: String, relativeTo root: String) -> Bool {
        // The root row's stored name can differ from its path component.
        if path == root { return true }
        let prefix = root == "/" ? "/" : root + "/"
        guard path.hasPrefix(prefix) else { return true }
        let components = path.dropFirst(prefix.count).split(separator: "/")
        guard let name = components.last else { return true }
        return Array(name.utf8).withUnsafeBufferPointer { bytes in
            matches(name: bytes) { parentMatches(components.dropLast().map(String.init)) }
        }
    }

    public func highlight(for item: FileMetadata, relativeTo root: String) -> FileSearchHighlight {
        let prefix = root == "/" ? "/" : root + "/"
        let relative = item.path.hasPrefix(prefix) ? item.path.dropFirst(prefix.count) : item.path[...]
        let ancestors = item.path == root ? [] : relative.split(separator: "/").dropLast().map(String.init)
        var nameTerms: [Term] = []
        var directoryTerms = Array(repeating: [Term](), count: ancestors.count)
        for path in paths {
            if let name = path.name { nameTerms.append(name) }
            if let indices = path.locations(in: ancestors) {
                for (index, term) in zip(indices, path.directories) { directoryTerms[index].append(term) }
            }
        }
        for word in words {
            if word.matches(item.name) { nameTerms.append(word) }
            else if let index = ancestors.lastIndex(where: word.matches) { directoryTerms[index].append(word) }
        }
        var offset = 0
        var parentSegments: [FileSearchHighlight.Segment] = []
        for (name, terms) in zip(ancestors, directoryTerms) {
            parentSegments += Self.segments(for: terms, in: name, offset: offset)
            offset += name.utf16.count + 1
        }
        return FileSearchHighlight(nameSegments: Self.segments(for: nameTerms, in: item.name),
                                   parentPath: ancestors.joined(separator: "/"), parentSegments: parentSegments)
    }

    private static func segments(for terms: [Term], in text: String, offset: Int = 0) -> [FileSearchHighlight.Segment] {
        guard !terms.isEmpty else { return [] }
        var owners = Array(repeating: Int.max, count: text.utf16.count)
        for term in terms {
            for range in term.highlights(in: text) {
                // Both ranges cover complete characters. In overlaps the first term wins.
                for position in range { owners[position] = min(owners[position], term.index) }
            }
        }
        var segments: [FileSearchHighlight.Segment] = []
        var position = 0
        while position < owners.count {
            let lower = position
            let term = owners[position]
            repeat { position += 1 } while position < owners.count && owners[position] == term
            if term != Int.max {
                segments.append(.init(range: (lower + offset)..<(position + offset), termIndex: term))
            }
        }
        return segments
    }
}
