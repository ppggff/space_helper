/// Read-only tables for one historical outline. The representation is
/// private to the query and never used to encode or decode a history file.
extension HistoricalChangeTree {
    struct Links: Sendable {
        /// In a large tree the two most common amounts are usually the
        /// first two interned zero balances. A leaf needs only its sibling.
        /// Many other rows have either no sibling or the preceding link.
        /// All other shapes, amounts and large name IDs use the full table.
        private struct Slot: Sendable, BitwiseCopyable {
            // Negative tags are complemented full-table indices. Otherwise
            // the low three bits store the link shape and the amount index.
            let tag: ID
            let target: ID

            private static let noSibling: ID = 2
            private static let previousSibling: ID = 4

            init(fullIndex: Int) {
                tag = ~ID(fullIndex)
                target = 0
            }

            init?(_ link: Link, index: Int) {
                guard link.name <= ID.max >> 3, link.amounts == 1 || link.amounts == 2 else { return nil }
                let base = (link.name << 3) | (link.amounts - 1)
                if link.first < 0 {
                    tag = base
                    target = link.next
                } else if link.next < 0 || link.next == ID(index) - 1 {
                    tag = base | (link.next < 0 ? Self.noSibling : Self.previousSibling)
                    target = link.first
                } else {
                    return nil
                }
            }

            func resolve(at index: Int, in full: ColumnBuffer<Link>) -> Link {
                if tag < 0 { return full[Int(~tag)] }
                let shape = tag & (Self.noSibling | Self.previousSibling)
                let sibling = shape == 0 ? target : (shape == Self.noSibling ? -1 : ID(index) - 1)
                return Link(name: tag >> 3, first: shape == 0 ? -1 : target,
                            next: sibling, amounts: (tag & 1) + 1)
            }
        }

        private let packed: ColumnBuffer<Slot>
        private let full: ColumnBuffer<Link>
        var cost: Int { packed.capacity * MemoryLayout<Slot>.stride + full.capacity * MemoryLayout<Link>.stride }

        init(_ links: ColumnBuffer<Link>, compact: Bool) throws {
            guard compact && links.count >= 131_072 else {
                full = links
                packed = .init()
                return
            }
            var result = ColumnBuffer<Slot>(), extra = ColumnBuffer<Link>()
            result.reserveCapacity(links.count)
            for (i, link) in links.enumerated() {
                if i.isMultiple(of: 8192) { try Task.checkCancellation() }
                if let slot = Slot(link, index: i) {
                    result.append(slot)
                } else {
                    result.append(Slot(fullIndex: extra.count))
                    extra.append(link)
                }
            }
            if result.capacity * MemoryLayout<Slot>.stride + extra.capacity * MemoryLayout<Link>.stride
                < links.capacity * MemoryLayout<Link>.stride {
                packed = result
                full = extra
            } else {
                packed = .init()
                full = links
            }
        }

        subscript(index: Int) -> Link {
            packed.isEmpty ? full[index] : packed[index].resolve(at: index, in: full)
        }
    }

    /// Adjacent component spellings often share long UTF-8 prefixes. Each
    /// group starts with a literal so a lookup examines at most 16 entries.
    /// Prefix lengths count bytes, even when a match ends inside a scalar.
    struct Components: Sendable {
        private static let groupSize = 16
        private let bytes: ColumnBuffer<UInt8>
        private let offsets: ColumnBuffer<Int>
        private let prefixes: ColumnBuffer<UInt8>
        var cost: Int { bytes.capacity + prefixes.capacity + offsets.capacity * MemoryLayout<Int>.stride }

        init(_ names: [String]) throws {
            var offsets = ColumnBuffer<Int>(), prefixes = ColumnBuffer<UInt8>()
            let compact = names.count >= 65_536
            offsets.reserveCapacity(names.count + 1)
            if compact { prefixes.reserveCapacity(names.count) }
            var length = 0
            for (i, name) in names.enumerated() {
                if i.isMultiple(of: 4096) { try Task.checkCancellation() }
                offsets.append(length)
                var prefix = 0
                if compact {
                    if !i.isMultiple(of: Self.groupSize) {
                        var a = names[i - 1], b = name
                        a.withUTF8 { left in
                            b.withUTF8 { right in
                                let end = min(255, left.count, right.count)
                                while prefix < end && left[prefix] == right[prefix] { prefix += 1 }
                            }
                        }
                    }
                    prefixes.append(UInt8(prefix))
                }
                length += name.utf8.count - prefix
            }
            offsets.append(length)
            var bytes = ColumnBuffer<UInt8>()
            bytes.reserveCapacity(length)
            for (i, name) in names.enumerated() {
                if i.isMultiple(of: 4096) { try Task.checkCancellation() }
                var value = name
                let skip = compact ? Int(prefixes[i]) : 0
                value.withUTF8 { bytes.append(contentsOf: UnsafeBufferPointer(rebasing: $0.dropFirst(skip))) }
            }
            self.offsets = offsets
            self.bytes = bytes
            self.prefixes = prefixes
        }

        subscript(index: Int) -> String {
            bytes.withUnsafeBufferPointer { bytes in
                let suffix = bytes[offsets[index]..<offsets[index + 1]]
                guard !prefixes.isEmpty && prefixes[index] > 0 else { return String(decoding: suffix, as: UTF8.self) }
                // Copy the suffix first, then recover only the missing prefix
                // from preceding names, stopping at the group's literal.
                let prefix = Int(prefixes[index])
                var result = [UInt8](repeating: 0, count: prefix)
                result.append(contentsOf: suffix)
                var stop = prefix, i = index - 1
                while stop > 0 {
                    let from = min(stop, Int(prefixes[i]))
                    if from < stop {
                        let start = offsets[i]
                        result.replaceSubrange(from..<stop, with: bytes[start..<(start + stop - from)])
                    }
                    stop = from
                    i -= 1
                }
                return String(decoding: result, as: UTF8.self)
            }
        }
    }
}
