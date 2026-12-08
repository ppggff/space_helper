import CSpaceHelper
import XCTest
@testable import SpaceHelperCore

final class CBatchTests: XCTestCase {
    func testParallelScanMatchesSerialAcrossWideBranch() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("space-helper-wide-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 0..<96 {
            let nested = root.appendingPathComponent("branch-\(index)/nested")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            try Data("some data".utf8).write(to: nested.appendingPathComponent("file.txt"))
        }

        var scanner = DirectoryScanner()
        scanner.workers = 1
        let (serial, serialProgress) = try scanner.buildReplacementIndex(root: root.path)
        scanner.workers = 6
        let (parallel, parallelProgress) = try scanner.buildReplacementIndex(root: root.path)

        XCTAssertTrue(serialProgress.issues.isEmpty)
        XCTAssertTrue(parallelProgress.issues.isEmpty)
        XCTAssertEqual(parallelProgress.directoriesVisited, 193)
        XCTAssertEqual(parallel.recordCount, 289)
        XCTAssertEqual(parallel.records, serial.records)
        XCTAssertEqual(parallel.totals, serial.totals)
    }

    func testCBatchMatchesEagerIndex() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("space-helper-cbatch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("one".utf8).write(to: root.appendingPathComponent("one.txt"))
        let folder = root.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("two".utf8).write(to: folder.appendingPathComponent("two.txt"))
        let nested = folder.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("three".utf8).write(to: nested.appendingPathComponent("three.txt"))
        let excluded = root.appendingPathComponent("excluded")
        try FileManager.default.createDirectory(at: excluded, withIntermediateDirectories: true)
        let scanner = DirectoryScanner(excludedPaths: [excluded.path])
        let report = try scanner.scan(root: root.path)
        let eager = IndexStore(rootPath: root.path, records: report.records)
        let direct = IndexStore(rootPath: root.path)
        direct.beginReplaceAll()
        _ = try scanner.scan(root: root.path, onRoot: { _ = direct.appendInitial($0) }) { batch, parentPath in
            direct.appendInitialBatch(batch, parentPath: parentPath)
        }
        direct.finishReplaceAll()
        XCTAssertEqual(direct.records, eager.records)
        XCTAssertEqual(direct.totals, eager.totals)
        let indexed = IndexStore(rootPath: root.path)
        indexed.beginReplaceAll(publishingPartialTotals: false)
        let progress = try scanner.scan(into: indexed)
        indexed.finishReplaceAll()
        XCTAssertTrue(progress.issues.isEmpty)
        XCTAssertEqual(indexed.records, eager.records)
        XCTAssertEqual(indexed.totals, eager.totals)
        XCTAssertEqual(indexed.peakScanDirectoryPaths, 0)
        XCTAssertNil(indexed.record(at: excluded.path))
    }

    func testReplacementIndexBuildsIdentitiesBeforeReturning() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("space-helper-replacement-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let original = root.appendingPathComponent("shared")
        let linked = folder.appendingPathComponent("linked")
        let unique = root.appendingPathComponent("unique")
        try Data([1]).write(to: original)
        try FileManager.default.linkItem(at: original, to: linked)
        try Data([2]).write(to: unique)

        var scanner = DirectoryScanner()
        scanner.workers = 1
        let (index, progress) = try scanner.buildReplacementIndex(root: root.path)
        XCTAssertTrue(progress.issues.isEmpty)
        XCTAssertEqual(index.recordCount, 5)
        let shared = try XCTUnwrap(index.record(at: original.path))
        XCTAssertEqual(index.identityToPath[shared.identity], PathRules.normalize(linked.path))

        let renamed = folder.appendingPathComponent("renamed")
        try FileManager.default.moveItem(at: unique, to: renamed)
        let newMetadata = try XCTUnwrap(scanner.metadata(at: renamed.path))
        XCTAssertTrue(index.apply(newMetadata))
        XCTAssertNil(index.record(at: unique.path))
        XCTAssertEqual(index.identityToPath[newMetadata.identity], PathRules.normalize(renamed.path))
        XCTAssertEqual(index.recordCount, 5)
    }

    func testDirectoryFinishesExactlyOnceAfterItsLastBatch() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("space-helper-cbatch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let exact = root.appendingPathComponent("exact")
        let empty = root.appendingPathComponent("empty")
        try FileManager.default.createDirectory(at: exact, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false)
        for index in 0..<1024 {
            try Data().write(to: exact.appendingPathComponent("file-\(index)"))
        }
        var events: [String: [Int]] = [:]
        let report = try DirectoryScanner().scan(root: root.path, onRoot: { _ in }, onDirectoryFinished: { path in
            events[path, default: []].append(-1)
        }) { batch, path in
            events[path, default: []].append(batch.count)
        }
        XCTAssertTrue(report.issues.isEmpty)
        XCTAssertEqual(events[PathRules.normalize(root.path)], [2, -1])
        XCTAssertEqual(events[PathRules.normalize(empty.path)], [0, -1])
        XCTAssertEqual(events[PathRules.normalize(exact.path)], [1024, -1])
    }

    func testIndexedBatchesKeepNamesPackedAcrossExclusions() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("space-helper-cbatch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let files = (0..<1025).map { root.appendingPathComponent("条目-\($0).dat") }
        for file in files {
            try Data().write(to: file)
        }
        let directories = ["条目-20.a", "条目-511.a", "条目-900.a"].map { root.appendingPathComponent($0) }
        let children = directories.map { $0.appendingPathComponent("child") }
        for (directory, child) in zip(directories, children) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            try Data().write(to: child)
        }
        let excluded = Set([files[16].path, files[512].path, directories[1].path])
        var scanner = DirectoryScanner(excludedPaths: excluded)
        scanner.workers = 1
        let indexed = IndexStore(rootPath: root.path)
        indexed.beginReplaceAll(publishingPartialTotals: false)
        let scanned = try scanner.scan(into: indexed)
        indexed.finishReplaceAll()

        XCTAssertTrue(scanned.issues.isEmpty)
        XCTAssertTrue(try XCTUnwrap(indexed.denseSnapshotLayout()).packedNames)
        let included = files + [directories[0], directories[2], children[0], children[2], root]
        let expected = Set(included.map { PathRules.normalize($0.path) }).subtracting(excluded.map(PathRules.normalize))
        XCTAssertEqual(Set(indexed.records.keys), expected)

        let metadata = try XCTUnwrap(scanner.metadata(at: root.path))
        let reader = try XCTUnwrap(metadata.path.withCString { SHDirectoryReaderCreate($0) })
        defer { SHDirectoryReaderDestroy(reader) }
        var state = SHScanCancellation()
        let result = withUnsafeMutablePointer(to: &state) { state in
            SHDirectoryReaderSetCancellation(reader, state)
            return metadata.path.withCString { path in
                SHStreamDirectory(reader, path, metadata.identity.deviceID, metadata.identity.fileID, { _, _, context in
                    if let context { SHCancelScan(context.assumingMemoryBound(to: SHScanCancellation.self)) }
                }, nil, state)
            }
        }
        XCTAssertEqual(result, ECANCELED)
    }
}

extension CBatchTests {
    func testPackedSearchHandlesUnalignedOffsetsAndRowBoundaries() {
        var names = Array(repeating: "zz", count: 4100)
        names[0] = ""
        names[15] = "ABC"
        names[16] = "Def"
        names[32] = String(repeating: "_", count: 70_000)
        names.replaceSubrange(256..<512, with: repeatElement("", count: 256))
        names[4095] = "cab"
        names[4096] = "cdef"
        names[4097] = ""
        names[4098] = "AbCdEF["
        names[4099] = "abcdef{"
        var blob: [UInt8] = []
        var offsets: [UInt8] = [0]
        for name in names {
            withUnsafeBytes(of: UInt32(blob.count)) { offsets.append(contentsOf: $0) }
            blob.append(contentsOf: name.utf8)
        }
        func check(_ offsets: SHPackedNameOffsets) {
            for text in ["abcdef", "[", "{", "cd", "longer-than-any-name"] {
                var ids: [UInt32] = []
                for start in stride(from: 0, to: names.count, by: 4096) {
                    let end = min(start+4096, names.count)
                    let endByte = names[..<end].reduce(0) { $0 + $1.utf8.count }
                    var output = Array(repeating: UInt32.max, count: end-start)
                    let count = SHMatchPackedNames(blob, offsets, endByte, UInt32(start), UInt32(end),
                                                   Array(text.utf8), text.utf8.count, &output)
                    ids.append(contentsOf: output.prefix(count))
                }
                XCTAssertEqual(ids, names.indices.filter { names[$0].lowercased().contains(text) }.map(UInt32.init))
            }
        }
        var compact = SnapshotResidentColumn()
        offsets.withUnsafeBytes { raw in
            check(SHPackedNameOffsets(bytes: raw.baseAddress! + 1, groups: nil))
            compact.append(UnsafeRawBufferPointer(rebasing: raw.dropFirst()), as: UInt32.self)
        }
        compact.withReader { check($0.packedNameOffsets) }
    }
}
