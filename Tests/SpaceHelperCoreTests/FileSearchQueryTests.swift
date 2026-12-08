import XCTest
@testable import SpaceHelperCore

final class FileSearchQueryTests: XCTestCase {
    func testWordsPathsAndExactTermsUseTheSameRulesAsHighlights() throws {
        try withFixture([
            "App/src/internal/App-Config-b-a-k.swift", "App/src/internal/App-Con-fig-bak.swift",
            "App/src/internal/space helper.txt", "App/src/报告-最终.pdf", "App/Tests/Report-Final.pdf",
            "Fixtures/config/src/unrelated.dat", "Fixtures/config/other.txt", "Fixtures/src-old/untitled.dat",
            "Library/emoji/👩‍💻A\u{301}b-空间使用报告.txt"
        ]) { root, store in
            func rows(_ text: String, fuzzy: Bool = false) throws -> [SearchResult] {
                try XCTUnwrap(store.activeFileSearch(FileSearchQuery(text, fuzzy: fuzzy), isCancelled: { false })).results
            }
            XCTAssertEqual(try rows("final report").map(\.metadata.name), ["Report-Final.pdf"])
            XCTAssertEqual(try rows("report final"), try rows("final report"))
            XCTAssertEqual(try rows("config src"), try rows("src config"))
            XCTAssertEqual(try rows("src config").map(\.metadata.name), ["App-Config-b-a-k.swift", "src"])
            XCTAssertEqual(try rows("src/config").map(\.metadata.name), ["App-Config-b-a-k.swift"])
            XCTAssertEqual(try rows("app/src/config"), try rows("src/config"))
            XCTAssertTrue(try rows("src/app/config").isEmpty)
            XCTAssertEqual(try rows("src/").map(\.metadata.name), [
                "internal", "App-Con-fig-bak.swift", "App-Config-b-a-k.swift", "space helper.txt", "报告-最终.pdf",
                "unrelated.dat", "untitled.dat"
            ])
            XCTAssertTrue(try rows("/").isEmpty)
            XCTAssertTrue(try rows("   ").isEmpty)
            XCTAssertEqual(try rows("src/=config", fuzzy: true).map(\.metadata.name), ["App-Config-b-a-k.swift"])
            XCTAssertEqual(try rows("=config bak", fuzzy: true).map(\.metadata.name), ["App-Config-b-a-k.swift"])
            XCTAssertEqual(try rows("=\"space helper\"", fuzzy: true).map(\.metadata.name), ["space helper.txt"])
            XCTAssertEqual(try rows("\"space helper\"", fuzzy: true), try rows("=\"space helper\"", fuzzy: true))
            XCTAssertEqual(try rows("最终 报告").map(\.metadata.name), ["报告-最终.pdf"])

            let match = try XCTUnwrap(try rows("src/=config bak", fuzzy: true).first)
            let highlight = FileSearchQuery("src/=config bak", fuzzy: true).highlight(for: match.metadata, relativeTo: root.path)
            XCTAssertEqual(highlight.parentPath, "App/src/internal")
            XCTAssertEqual(highlight.parentRanges, [4..<7])
            XCTAssertEqual(highlight.nameRanges, [4..<10, 11..<12, 13..<14, 15..<16])
            XCTAssertEqual(highlight.parentSegments.map(\.termIndex), [0])
            XCTAssertEqual(highlight.nameSegments.map(\.termIndex), [1, 2, 2, 2])

            let overlapping = FileSearchQuery("con config").highlight(for: match.metadata, relativeTo: root.path)
            XCTAssertEqual(overlapping.nameRanges, [4..<10])
            XCTAssertEqual(overlapping.nameSegments.map(\.range), [4..<7, 7..<10])
            XCTAssertEqual(overlapping.nameSegments.map(\.termIndex), [0, 1])

            let unicode = try XCTUnwrap(try rows("空报", fuzzy: true).first { $0.metadata.name.hasPrefix("👩‍💻") })
            let unicodeHit = FileSearchQuery("空报", fuzzy: true).highlight(for: unicode.metadata, relativeTo: root.path)
            let unicodeName = unicode.metadata.name as NSString
            XCTAssertEqual(unicodeHit.nameRanges.map { unicodeName.substring(with: NSRange(location: $0.lowerBound, length: $0.count)) }, ["空", "报"])
        }
    }

    func testScopedSearchCapsAfterFilteringAndRechecksRenamedMappedAncestors() throws {
        let outside = (0..<110).map { "Alpha/target-\(String(format: "%03d", $0)).txt" }
        try withFixture(outside + ["Zulu/live/target.txt", "Zulu-old/target.txt"]) { root, store in
            let zulu = root.appendingPathComponent("Zulu")
            let query = FileSearchQuery("target")
            let pathQuery = FileSearchQuery("live/target")
            let global = try XCTUnwrap(store.activeFileSearch(query, isCancelled: { false }))
            XCTAssertEqual(global.results.count, 100)
            XCTAssertTrue(global.results.allSatisfy { $0.metadata.path.hasPrefix(root.appendingPathComponent("Alpha").path + "/") })
            let scoped = try XCTUnwrap(store.activeFileSearch(query, inDirectory: zulu.path, isCancelled: { false }))
            XCTAssertEqual(scoped.results.map(\.id), [zulu.appendingPathComponent("live/target.txt").path])
            XCTAssertEqual(scoped.strategy, "subtree")
            XCTAssertEqual(store.activeFileSearch(query, inDirectory: zulu.path, isCancelled: { false })?.strategy, "repeat")
            XCTAssertEqual(store.activeFileSearch(pathQuery, isCancelled: { false })?.results, scoped.results)

            let live = zulu.appendingPathComponent("live")
            let archive = zulu.appendingPathComponent("archive")
            try FileManager.default.moveItem(at: live, to: archive)
            let renamed = try XCTUnwrap(DirectoryScanner().metadata(at: archive.path))
            XCTAssertTrue(store.move(from: live.path, to: archive.path, metadata: renamed))
            XCTAssertEqual(store.activeFileSearch(pathQuery, isCancelled: { false })?.results, [])
            XCTAssertEqual(store.activeFileSearch(FileSearchQuery("archive/target"), isCancelled: { false })?.results.map(\.id),
                           [archive.appendingPathComponent("target.txt").path])
            XCTAssertNil(store.activeFileSearch(query, inDirectory: zulu.path, isCancelled: { true }))
        }
    }

    func testFzfAlignmentPrefersAContiguousWordAndPreservesOriginalGraphemes() throws {
        try withFixture(["a_____b___abc.txt", "a\u{301}b.txt", "prefix-ss-X.txt", "👩‍💻-ab.txt"]) { root, store in
            func hit(_ text: String, in name: String, fuzzy: Bool = true) throws -> FileSearchHighlight {
                let query = FileSearchQuery(text, fuzzy: fuzzy)
                let rows = try XCTUnwrap(store.activeFileSearch(query, isCancelled: { false })).results
                let item = try XCTUnwrap(rows.first { $0.metadata.name == name })
                return query.highlight(for: item.metadata, relativeTo: root.path)
            }
            XCTAssertEqual(try hit("abc", in: "a_____b___abc.txt").nameRanges, [10..<13])
            XCTAssertEqual(try hit("a", in: "a\u{301}b.txt", fuzzy: false).nameRanges, [0..<2])
            XCTAssertEqual(try hit("ßx", in: "prefix-ss-X.txt").nameRanges, [7..<9, 10..<11])
            XCTAssertEqual(try hit("ab", in: "👩‍💻-ab.txt").nameRanges, [6..<8])
        }
    }

    func testDirectoryOnlySearchRanksDistinctDescendantsAcrossMatchingTrees() throws {
        let paths = (0..<105).map { "A/source/sub/\(String(format: "%03d", $0))" }
        try withFixture(paths + ["A/source/source-extra/match", "B/source/other", "B/unrelated/file"]) { root, store in
            func rows(_ text: String, fuzzy: Bool = false) throws -> [String] {
                let result = try XCTUnwrap(store.activeFileSearch(FileSearchQuery(text, fuzzy: fuzzy), isCancelled: { false }))
                XCTAssertEqual(result.strategy, "directory-tree")
                return result.results.map { String($0.id.dropFirst(root.path.count + 1)) }
            }
            let a = ["A/source/source-extra", "A/source/source-extra/match", "A/source/sub"] + paths
            XCTAssertEqual(try rows("source/"), Array(a.sorted().prefix(100)))
            XCTAssertEqual(try rows("source/source/"), ["A/source/source-extra/match"])
            XCTAssertEqual(try rows("src/source/", fuzzy: true), ["A/source/source-extra/match"])
            XCTAssertEqual(try rows("files/source/"), [])
        }
    }

    func testStructuredSearchReuseWithUnrelatedWritesAndInvalidateMatchingRowsAndTotals() throws {
        try withFixture(["Alpha/live/folder/file.txt", "Gamma/elsewhere.txt"]) { root, store in
            let query = FileSearchQuery("live/")
            func search() throws -> (results: [SearchResult], scannedIndex: Bool, strategy: String) {
                try XCTUnwrap(store.activeFileSearch(query, isCancelled: { false }))
            }
            @discardableResult func insert(_ relativePath: String) throws -> String {
                let path = root.appendingPathComponent(relativePath)
                try Data([1]).write(to: path)
                XCTAssertTrue(store.insert(try XCTUnwrap(DirectoryScanner().metadata(at: path.path))))
                return path.path
            }

            let first = try search()
            XCTAssertEqual(first.results.map(\.metadata.name), ["folder", "file.txt"])
            let unrelated = try insert("Gamma/new.txt")
            XCTAssertEqual(try search().strategy, "repeat")
            XCTAssertTrue(store.remove(at: unrelated))
            XCTAssertEqual(try search().results, first.results)

            let newMatch = try insert("Alpha/live/folder/new.txt")
            let newPage = try search()
            XCTAssertEqual(newPage.results.map(\.metadata.name), ["folder", "file.txt", "new.txt"])
            XCTAssertNotEqual(newPage.results.first?.totals, first.results.first?.totals)
            XCTAssertTrue(store.remove(at: newMatch))
            XCTAssertEqual(try search().results, first.results)

            let live = root.appendingPathComponent("Alpha/live")
            let renamed = root.appendingPathComponent("Alpha/archive")
            try FileManager.default.moveItem(at: live, to: renamed)
            XCTAssertTrue(store.move(from: live.path, to: renamed.path,
                                     metadata: try XCTUnwrap(DirectoryScanner().metadata(at: renamed.path))))
            XCTAssertTrue(try search().results.isEmpty)
        }
    }

    private func withFixture(_ files: [String], _ body: (URL, IndexStore) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("space-helper-search-\(UUID().uuidString)")
        let root = directory.appendingPathComponent("files")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for file in files {
            let path = root.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: path)
        }
        let store = IndexStore(rootPath: root.path, records: try DirectoryScanner().scan(root: root.path).records)
        let snapshots = SnapshotStore()
        let snapshot = directory.appendingPathComponent("test.shidx")
        try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: nil), to: snapshot)
        try body(root, snapshots.store(from: snapshots.load(from: snapshot)))
    }
}
