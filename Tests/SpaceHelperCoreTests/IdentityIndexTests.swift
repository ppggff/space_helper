import XCTest
@testable import SpaceHelperCore

final class IdentityIndexTests: XCTestCase {
    func testColdSlotsPreserveTombstonesCopiesAndGrowth() {
        func key(_ row: UInt32) -> FileIdentity { .init(deviceID: 3, fileID: UInt64(row)) }
        let index = IdentityIndex()
        index.reserveCapacity(131072, identityAt: key)
        index.set(0..<70_000, identityAt: key)
        for i: UInt32 in 0..<500 { index.removeValue(forKey: key(i), identityAt: key) }
        let bytes = index.bytes
        index.pack()
        XCTAssertLessThan(index.bytes, bytes)
        let copy = index.copy()
        for i: UInt32 in 0..<70_000 {
            XCTAssertEqual(index.id(for: key(i), identityAt: key), i < 500 ? nil : i)
        }
        index.removeValue(forKey: key(65000), identityAt: key)
        index.set(25, for: key(25), identityAt: key)
        XCTAssertEqual(index.id(for: key(25), identityAt: key), 25)
        XCTAssertNil(copy.id(for: key(25), identityAt: key))
        XCTAssertEqual(copy.id(for: key(65000), identityAt: key), 65000)
        index.set(70_000..<120_000, identityAt: key)
        XCTAssertNil(index.id(for: key(65000), identityAt: key))
        XCTAssertEqual(index.id(for: key(119999), identityAt: key), 119999)
        XCTAssertEqual(index.count, 119500)
    }

    func testMappedTableUsesTheRowCountAndKeepsEveryEntryAcrossWrapAndGrowth() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = try XCTUnwrap(DirectoryScanner().metadata(at: folder.path))
        var keys = [root.identity]
        var records = [root]
        for i in 1..<6_600 {
            let key = FileIdentity(deviceID: 7, fileID: UInt64(i))
            keys.append(key)
            records.append(FileMetadata(path: root.path + "/\(i)", identity: key, physicalDeviceID: 7, kind: .file,
                                        logicalSize: 0, allocatedSize: 0, dataAllocatedSize: 0, linkCount: 1, cloneID: nil,
                                        cloneReferenceCount: 0, flags: 0, extendedFlags: 0,
                                        modificationSeconds: 0, modificationNanoseconds: 0))
        }
        let file = folder.appendingPathComponent("rows.shidx")
        let store = IndexStore(rootPath: root.path, records: records)
        try writeBinary(SnapshotStore().makeSnapshot(from: store, fsEventsUUID: nil), to: file)
        let table = IdentityIndex()
        table.load(from: try MappedBinaryBase(url: file))
        let initial = table.capacity
        XCTAssertLessThan(initial, 16_384)
        XCTAssertNotEqual(initial.nonzeroBitCount, 1)
        let frozen = table.copy()
        func identity(_ id: UInt32) -> FileIdentity { keys[Int(id)] }
        for i in stride(from: 1, to: keys.count, by: 3) {
            table.removeValue(forKey: keys[i], identityAt: identity)
        }
        for i in keys.count..<14_000 {
            keys.append(FileIdentity(deviceID: 8, fileID: UInt64(i)))
            table.set(UInt32(i), for: keys[i], identityAt: identity)
        }
        XCTAssertGreaterThan(table.capacity, initial)
        for i in keys.indices {
            let removed = i < records.count && i % 3 == 1
            XCTAssertEqual(table.id(for: keys[i], identityAt: identity), removed ? nil : UInt32(i))
            XCTAssertEqual(frozen.id(for: keys[i], identityAt: identity), i < records.count ? UInt32(i) : nil)
        }
    }

    func testDeletionChurnCompactsWithoutGrowingTheTable() {
        let table = IdentityIndex()
        func key(_ row: UInt32) -> FileIdentity { FileIdentity(deviceID: 1, fileID: UInt64(row) + 1) }
        let capacity = table.capacity
        for i: UInt32 in 0..<100_000 {
            table.set(i, for: key(i), identityAt: key)
            table.removeValue(forKey: key(i), identityAt: key)
        }
        XCTAssertEqual(table.count, 0)
        XCTAssertEqual(table.capacity, capacity)
    }

    func testMappedIdentityTagsPreserveHardLinksAndWideRowIDs() throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("space-helper-identity-\(UUID())")
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }

        let root = try XCTUnwrap(DirectoryScanner().metadata(at: fixture.path))
        let files = (0..<600).map { offset in
            let name = "row-\(offset)"
            return FileMetadata(path: PathRules.join(root.path, name), name: name,
                                identity: FileIdentity(deviceID: root.identity.deviceID, fileID: (1 << 55) + UInt64(offset)),
                                physicalDeviceID: root.physicalDeviceID, kind: .file, logicalSize: 0,
                                allocatedSize: 0, dataAllocatedSize: 0, linkCount: 1, cloneID: nil,
                                cloneReferenceCount: 0, flags: 0, extendedFlags: 0,
                                modificationSeconds: 0, modificationNanoseconds: 0)
        }
        let linked = files[0].replacing(path: PathRules.join(root.path, "linked"), name: "linked")
        let store = IndexStore(rootPath: root.path, records: [root] + files + [linked])
        let url = fixture.appendingPathComponent("tagged.shidx")
        try writeBinary(SnapshotStore().makeSnapshot(from: store, fsEventsUUID: nil), to: url)
        let base = try MappedBinaryBase(url: url)
        let index = IdentityIndex()
        index.load(from: base)

        var identities: [UInt32: FileIdentity] = [:]
        var expected: [FileIdentity: UInt32] = [:]
        for row in 0..<UInt32(base.recordCount) {
            let identity = FileIdentity(deviceID: base.value(.deviceIDs, row, as: Int32.self),
                                        fileID: base.value(.fileIDs, row, as: UInt64.self))
            identities[row] = identity
            expected[identity] = row
        }
        let identityAt: (UInt32) -> FileIdentity = { identities[$0]! }
        XCTAssertEqual(index.capacity, 1024)
        XCTAssertEqual(index.count, expected.count)
        for (identity, row) in expected {
            XCTAssertEqual(index.id(for: identity, identityAt: identityAt), row)
        }

        let frozen = index.copy()
        let removed = files[0].identity
        index.removeValue(forKey: removed, identityAt: identityAt)
        XCTAssertNil(index.id(for: removed, identityAt: identityAt))
        XCTAssertEqual(frozen.id(for: removed, identityAt: identityAt), expected.removeValue(forKey: removed))

        let largeRow: UInt32 = 1 << 24
        let additional = FileIdentity(deviceID: Int32.min, fileID: UInt64.max)
        identities[largeRow] = additional
        expected[additional] = largeRow
        index.set(largeRow, for: additional, identityAt: identityAt)
        var iterated: [FileIdentity: UInt32] = [:]
        index.forEach(identityAt: identityAt) { iterated[$0] = $1 }
        XCTAssertEqual(iterated, expected)
        XCTAssertEqual(index.id(for: additional, identityAt: identityAt), largeRow)
    }

    func testIdentityIndexSupportsRehashUpdateDeleteAndIteration() {
        let index = IdentityIndex()
        var identities: [UInt32: FileIdentity] = [:]
        let identityAt: (UInt32) -> FileIdentity = { identities[$0]! }
        for value in 0..<5000 {
            let identity = FileIdentity(deviceID: Int32(value % 7), fileID: UInt64(value))
            identities[UInt32(value)] = identity
            index.set(UInt32(value), for: identity, identityAt: identityAt)
        }
        XCTAssertEqual(index.count, 5000)
        for value in 0..<5000 {
            let identity = FileIdentity(deviceID: Int32(value % 7), fileID: UInt64(value))
            XCTAssertEqual(index.id(for: identity, identityAt: identityAt), UInt32(value))
        }
        let updated = FileIdentity(deviceID: 1, fileID: 42)
        identities[99] = updated
        index.set(99, for: updated, identityAt: identityAt)
        XCTAssertEqual(index.id(for: updated, identityAt: identityAt), 99)
        index.removeValue(forKey: updated, identityAt: identityAt)
        XCTAssertNil(index.id(for: updated, identityAt: identityAt))
        var iterated = 0
        index.forEach(identityAt: identityAt) { _, _ in iterated += 1 }
        XCTAssertEqual(iterated, index.count)
        index.removeAll()
        XCTAssertEqual(index.count, 0)
    }
}
