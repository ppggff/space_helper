// Both live index walks and frozen history trees resolve ownership before sign filtering.
struct RapidBranch {
    var listed: Int64 = 0
    var count = 0
    var single: String?
    var files: Int64 = 0
    var childNet: Int64 = 0
    var smallPeers = 0
    var mixed = false

    mutating func finish(path: String, delta: Int64, parentDelta: Int64, minimum: UInt64,
                         smart: Bool, output: inout [String: DirectoryActivityWindow.Entry], up: inout RapidBranch) {
        typealias Entry = DirectoryActivityWindow.Entry
        func qualifies(_ n: Int64) -> Bool { n != 0 && n.magnitude >= minimum }
        let remaining = delta - listed
        // Keep separate qualifying branches and opposite signs. Group a
        // dispersed set of small siblings when no one branch dominates.
        if smart, count == 1, let single = self.single, let row = output[single],
           smallPeers >= 2, !mixed, files == 0, childNet == delta,
           qualifies(delta), (row.delta > 0) == (delta > 0),
           Double(row.delta.magnitude) < 0.7 * Double(delta.magnitude) {
            output.removeValue(forKey: single)
            output[path] = Entry(delta: delta)
            listed = delta
            self.single = path
        } else if qualifies(remaining) {
            output[path] = Entry(delta: remaining, remainder: count > 0)
            listed = delta
            count += 1
            self.single = path
        }
        up.listed += listed
        up.count += count
        if count == 1 { up.single = single }
        if count == 0 && delta != 0 { up.smallPeers += 1 }
        if delta != 0 && (delta > 0) != (parentDelta > 0) { up.mixed = true }
    }
}
