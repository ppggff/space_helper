import Foundation

/// Changes to one store, reduced to those that still matter when they are
/// replayed. A directory tree that was built and deleted again leaves nothing.
struct NetChanges {
    typealias Change = IndexStore.SaveChanges.Mutation

    private struct Entry {
        var change: Change
        var cost: Int
    }

    private static let window = 16_384
    private let limit: Int
    private var entries: [Entry] = []
    private var reduceAbove = NetChanges.window
    private(set) var valid = true
    private(set) var work = 0
    /// All work ever added, including what was reduced away.
    private(set) var addedWork = 0

    init(limit: Int) { self.limit = limit }

    var changes: [Change] { entries.map(\.change) }

    mutating func append(_ change: Change, cost: Int) {
        guard valid else { return }
        entries.append(Entry(change: change, cost: cost))
        work += cost
        addedWork += cost
        reduceIfNeeded()
    }

    /// Puts back changes frozen for a checkpoint that was not written.
    mutating func prepend(_ earlier: NetChanges) {
        guard valid else { return }
        entries.insert(contentsOf: earlier.entries, at: 0)
        work += earlier.work
        addedWork += earlier.addedWork
        reduceIfNeeded()
    }

    // Waiting for the list to double keeps the cost per change constant.
    private mutating func reduceIfNeeded() {
        guard work > reduceAbove else { return }
        reduce()
        reduceAbove = max(Self.window, 2 * work)
        guard work > limit else { return }
        valid = false
        entries = []
    }

    /// Walks back from the latest change, so the fate of a path is known
    /// before the changes that led to it.
    mutating func reduce() {
        var kept: [Entry?] = entries
        entries = []
        var known = Known()

        func remove(_ path: String, cost: Int, at index: Int) {
            let key = PathKey(path)
            known.updates[key] = nil
            known.departures[key] = nil
            if let (parent, removal) = known.removal(covering: key), parent != key {
                kept[removal]!.cost += cost
                kept[index] = nil
            } else {
                kept[index] = Entry(change: .remove(path), cost: cost)
                known.setRemoval(index, of: key)
            }
        }

        for index in kept.indices.reversed() {
            let entry = kept[index]!
            switch entry.change {
            case .update(let item):
                let key = PathKey(item.path)
                if known.departure(from: key) != nil || known.update(of: key) != nil || known.removal(covering: key) != nil {
                    kept[index] = nil
                } else {
                    known.updates[key] = index
                }
            case .insert(let item):
                let key = PathKey(item.path)
                let update = known.update(of: key), departure = known.departure(from: key)
                known.updates[key] = nil
                known.departures[key] = nil
                if let departure, case .move(_, let moved) = kept[departure]!.change {
                    kept[departure]!.change = .insert(moved)
                    kept[index] = nil
                } else if let (path, removal) = known.removal(covering: key) {
                    kept[index] = nil
                    if path == key {
                        kept[removal] = nil
                        known.setRemoval(nil, of: key)
                    } else {
                        kept[removal]!.cost -= 1
                    }
                } else if let update, case .update(let latest) = kept[update]!.change, Self.canMerge(item, latest) {
                    kept[index]!.change = .insert(latest)
                    kept[update] = nil
                }
            case .remove(let path):
                remove(path, cost: entry.cost, at: index)
            case .move(let source, let item):
                let key = PathKey(item.path), origin = PathKey(source)
                let folder = item.kind == .directory
                let update = known.update(of: key)
                let movesOn = known.departure(from: key) != nil
                let removal = known.removal(covering: key)
                known.updates[key] = nil
                known.departures[key] = nil
                if !movesOn, let (path, removal) = removal, path == key, !folder || !known.hasExit(from: key, before: removal) {
                    let cost = kept[removal]!.cost
                    kept[removal] = nil
                    known.setRemoval(nil, of: key)
                    remove(source, cost: cost, at: index)
                } else if folder || item.linkCount != 1 || movesOn && removal != nil {
                    // Everything below a moved directory changes its path. Links
                    // and rows that pass through a deleted folder need it to exist.
                    known.keep(origin, movedFolderAt: folder ? index : nil)
                    known.keep(key, movedFolderAt: folder ? index : nil)
                } else if let (_, removal) = removal {
                    kept[removal]!.cost -= 1
                    remove(source, cost: 1, at: index)
                } else {
                    if let update, case .update(let latest) = kept[update]!.change, Self.canMerge(item, latest) {
                        kept[index]!.change = .move(source, latest)
                        kept[update] = nil
                    }
                    known.updates[origin] = nil
                    known.addDeparture(index, from: origin)
                }
            }
        }
        entries = kept.compactMap { $0 }
        work = entries.reduce(0) { $0 + $1.cost }
    }

    // The last link written owns a shared identity, so its update has to stay
    // behind changes to the other links.
    private static func canMerge(_ earlier: FileMetadata, _ later: FileMetadata) -> Bool {
        earlier.kind == .directory || earlier.linkCount == 1 && later.linkCount == 1
    }

    /// What the changes visited so far, all of them later, say about a path.
    private struct Known {
        var updates: [PathKey: Int] = [:]
        // Files that left this path. Their own row must stay reachable.
        var departures: [PathKey: Int] = [:]
        private var removals: [PathKey: Int] = [:]
        // The first folder move from or to a path. What was learned about paths
        // below it belongs to other rows before the move.
        private var folderMoves: [PathKey: Int] = [:]
        // The first file that left a folder or its subfolders.
        private var exits: [PathKey: Int] = [:]
        // Neighboring changes usually share their parent.
        private var cachedFolder: PathKey?
        private var cached = Above()

        private struct Above {
            var removal: (path: PathKey, index: Int)?
            var folderMove = Int.max
        }

        func hasExit(from folder: PathKey, before index: Int) -> Bool {
            exits[folder].map { $0 < index } ?? false
        }

        mutating func update(of path: PathKey) -> Int? {
            updates[path].flatMap { $0 < folderMove(at: path) ? $0 : nil }
        }

        mutating func departure(from path: PathKey) -> Int? {
            departures[path].flatMap { $0 < folderMove(at: path) ? $0 : nil }
        }

        mutating func addDeparture(_ index: Int, from path: PathKey) {
            departures[path] = index
            var next = path.parent
            while let folder = next {
                exits[folder] = index
                next = folder.parent
            }
        }

        /// The deletion of this path or of the closest folder above it.
        mutating func removal(covering path: PathKey) -> (PathKey, Int)? {
            guard !removals.isEmpty else { return nil }
            if let index = removals[path], index < folderMove(at: path) { return (path, index) }
            return above(path).removal
        }

        mutating func setRemoval(_ index: Int?, of path: PathKey) {
            removals[path] = index
            invalidate(path)
        }

        /// Forgets what is known about a path, so earlier changes to it stay.
        mutating func keep(_ path: PathKey, movedFolderAt index: Int?) {
            updates[path] = nil
            departures[path] = nil
            if let index { folderMoves[path] = index }
            var next: PathKey? = path
            while let current = next {
                removals[current] = nil
                next = current.parent
            }
            cachedFolder = nil
        }

        private mutating func folderMove(at path: PathKey) -> Int {
            guard !folderMoves.isEmpty else { return .max }
            return min(folderMoves[path] ?? .max, above(path).folderMove)
        }

        private mutating func above(_ path: PathKey) -> Above {
            guard let folder = path.parent else { return Above() }
            if folder == cachedFolder { return cached }
            var result = Above()
            var next: PathKey? = folderMoves.isEmpty ? nil : folder
            while let current = next {
                result.folderMove = min(result.folderMove, folderMoves[current] ?? .max)
                next = current.parent
            }
            next = folder
            while let current = next, result.removal == nil {
                if let index = removals[current], index < result.folderMove { result.removal = (current, index) }
                next = current.parent
            }
            cachedFolder = folder
            cached = result
            return result
        }

        private mutating func invalidate(_ path: PathKey) {
            if let folder = cachedFolder, folder == path || folder.isBelow(path) { cachedFolder = nil }
        }
    }

    /// Equal under the same rule as names in the index, which follows String.
    private struct PathKey: Hashable {
        private let path: Substring.UTF8View

        init(_ path: String) {
            let ascii = path.utf8.allSatisfy { $0 < 0x80 }
            self.path = (ascii ? path : path.precomposedStringWithCanonicalMapping)[...].utf8
        }
        private init(_ path: Substring.UTF8View) { self.path = path }

        var parent: PathKey? {
            guard path.count > 1, let slash = path.lastIndex(of: UInt8(ascii: "/")) else { return nil }
            return PathKey(slash == path.startIndex ? path[...slash] : path[..<slash])
        }

        func isBelow(_ folder: PathKey) -> Bool {
            path.count > folder.path.count && path.starts(with: folder.path)
                && (folder.path.last == UInt8(ascii: "/") || path.dropFirst(folder.path.count).first == UInt8(ascii: "/"))
        }

        static func == (left: PathKey, right: PathKey) -> Bool {
            left.path.elementsEqual(right.path)
        }

        func hash(into hasher: inout Hasher) {
            if path.withContiguousStorageIfAvailable({ hasher.combine(bytes: UnsafeRawBufferPointer($0)) }) == nil {
                for byte in path { hasher.combine(byte) }
            }
        }
    }
}
