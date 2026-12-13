/// Tracks directory lookups by cache slot. Slot zero links the oldest
/// and newest entries. Evicted slots are reused by subsequent insertions.
struct LookupRecency {
    private struct Link {
        var parent: UInt32 = 0
        var previous = 0
        var next = 0
    }

    private let limit: Int
    private var used = 0
    private var links = [Link()]
    private var free = 0

    init(limit: Int) { self.limit = limit }

    var victim: UInt32? {
        used > limit ? links[links[0].next].parent : nil
    }

    mutating func insert(_ parent: UInt32, cost: Int) -> Int {
        let slot: Int
        if free == 0 {
            slot = links.count
            links.append(Link())
        } else {
            slot = free
            free = links[slot].next
        }
        links[slot].parent = parent
        append(slot)
        used += cost
        return slot
    }

    mutating func touch(_ slot: Int) {
        guard links[slot].next != 0 else { return }
        unlink(slot)
        append(slot)
    }

    mutating func remove(_ slot: Int, cost: Int) {
        unlink(slot)
        used -= cost
        links[slot].next = free
        free = slot
    }

    mutating func removeAll() {
        self = Self(limit: limit)
    }

    private mutating func unlink(_ slot: Int) {
        let previous = links[slot].previous, next = links[slot].next
        links[previous].next = next
        links[next].previous = previous
    }

    private mutating func append(_ slot: Int) {
        let last = links[0].previous
        links[slot].previous = last
        links[slot].next = 0
        links[last].next = slot
        links[0].previous = slot
    }
}
