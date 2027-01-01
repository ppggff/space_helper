import ServiceManagement
import SwiftUI
import XCTest
@testable import SpaceHelperApp
@testable import SpaceHelperCore
import SpaceHelperProtocol

@MainActor
final class PresentationTests: XCTestCase {
    func testSwipeGestures() throws {
        var swipe = DirectorySwipeGesture()
        swipe.add(horizontal: 2, vertical: 5, naturalScrolling: true)
        swipe.add(horizontal: 13, vertical: 3, naturalScrolling: true)
        guard swipe.displacement == 15, swipe.direction == nil else {
            throw Failure("A short swipe should move the panel without navigating")
        }
        swipe.add(horizontal: 14, vertical: 2, naturalScrolling: true)
        guard swipe.displacement == 29, swipe.direction == .back else {
            throw Failure("A horizontal swipe with a diagonal start was missed")
        }
        swipe.add(horizontal: -21, vertical: 0, naturalScrolling: true)
        guard swipe.displacement == 0, swipe.direction == nil else { throw Failure("Reversing a swipe did not cancel navigation") }
        var forward = DirectorySwipeGesture()
        forward.add(horizontal: 32, vertical: 4, naturalScrolling: false)
        guard forward.direction == .forward else { throw Failure("Swipe direction depended on natural scrolling") }
        var vertical = DirectorySwipeGesture()
        vertical.add(horizontal: 28, vertical: 35, naturalScrolling: true)
        vertical.add(horizontal: 90, vertical: -12, naturalScrolling: true)
        guard vertical.displacement == 0, vertical.direction == nil else {
            throw Failure("Vertical scrolling moved the directory panel")
        }
        var diagonal = DirectorySwipeGesture()
        diagonal.add(horizontal: 35, vertical: 1, naturalScrolling: true)
        diagonal.add(horizontal: 3, vertical: 50, naturalScrolling: true)
        guard diagonal.displacement == 38, diagonal.direction == .back else {
            throw Failure("A vertical drift cancelled a horizontal swipe")
        }
        let frames: [DashboardPane: CGRect] = [
            .map: CGRect(x: 0, y: 0, width: 300, height: 420),
            .changes: CGRect(x: 308, y: 0, width: 240, height: 230),
            .directory: CGRect(x: 308, y: 238, width: 240, height: 182)
        ]
        for (pane, frame) in frames {
            guard DashboardSwipeInput.pane(at: CGPoint(x: frame.midX, y: frame.midY), frames: frames) == pane else {
                throw Failure("Swipe did not route to its starting panel")
            }
        }
        let divider = CGPoint(x: 304, y: 110)
        let overlap: [DashboardPane: CGRect] = [.map: frames[.map]!, .changes: frames[.map]!]
        guard DashboardSwipeInput.pane(at: divider, frames: frames) == nil,
              DashboardSwipeInput.pane(at: CGPoint(x: 150, y: 100), frames: overlap) == nil else {
            throw Failure("A gesture in a divider or an ambiguous panel range was accepted")
        }
        let router = DashboardSwipeInput.Region()
        var routed: [DashboardSwipeEvent] = []
        router.report = { routed.append($0) }
        router.route(phase: .began, startingIn: .changes, horizontal: 2, vertical: 0, naturalScrolling: true)
        router.route(phase: .changed, startingIn: .map, horizontal: 40, vertical: 0, naturalScrolling: true)
        router.route(phase: .ended, startingIn: .directory, horizontal: 0, vertical: 0, naturalScrolling: true)
        guard routed.isEmpty else { throw Failure("Chart swipes entered directory navigation") }
        let verticalStart = router.route(phase: .began, startingIn: .directory, horizontal: 0, vertical: 12, naturalScrolling: true)
        let verticalDrift = router.route(phase: .changed, startingIn: .directory, horizontal: 36, vertical: 1, naturalScrolling: true)
        router.route(phase: .ended, startingIn: nil, horizontal: 0, vertical: 0, naturalScrolling: true)
        guard !verticalStart, !verticalDrift, routed.isEmpty else {
            throw Failure("Vertical scrolling activated a page preview")
        }
        router.route(phase: .began, startingIn: .map, horizontal: 2, vertical: 0, naturalScrolling: true)
        let claimed = router.route(phase: .changed, startingIn: .changes, horizontal: 40, vertical: 0, naturalScrolling: true)
        let finished = router.route(phase: .ended, startingIn: .directory, horizontal: 0, vertical: 0, naturalScrolling: true)
        guard claimed, finished, routed.count == 3, case .began? = routed.first?.update,
              routed.allSatisfy({ $0.pane == .map }),
              routed.contains(where: { if case .moved(42) = $0.update { true } else { false } }),
              case .ended(.back)? = routed.last?.update else {
            throw Failure("A swipe stopped belonging to the panel where it began")
        }
    }

    func testDiskAccessProbe() throws {
        let probeCases: [([Int32], DiskAccessStatus)] = [
            ([0, ENOENT], .granted), ([ENOENT, ENOENT], .inconclusive),
            ([0, EIO], .inconclusive), ([EIO, 0], .inconclusive),
            ([0, EPERM], .denied), ([EACCES], .denied)
        ]
        for (codes, expected) in probeCases {
            var iterator = codes.makeIterator()
            let actual = DiskAccessSettings.read(paths: codes.map { _ in "/fixture" }) { _ in iterator.next()! }.status
            guard actual == expected else { throw Failure("Unexpected protected-file probe result") }
        }
        guard DiskAccessSettings.openProtectedFile("/") != 0 else { throw Failure("A directory cannot verify protected-file access") }
    }

    func testChangeHighlights() throws {
        let highlights = ChangeView.highlights(["e": -1, "c": -2, "d": -2, "z": 6, "a": 5, "b": 5, "zero": 0])
        guard highlights.map(\.path) == ["z", "a", "d", "c"] else { throw Failure("Changed extrema ordering") }
    }

    func testByteLabels() throws {
        let sizes: [Int64] = [.min, -1, 0, 1, 999, 1_000, 1_024, 999_999, 1_000_000, 1 << 40, .max]
        for pass in 0...1 {
            for size in sizes {
                for language in InterfaceLanguage.allCases {
                    let style = ByteCountFormatStyle(style: .file, spellsOutZero: false).locale(language.locale)
                    let first = language.bytes(size)
                    guard first == max(0, size).formatted(style), language.bytes(size) == first else {
                        throw Failure("Cached capacity label differs from the system formatter")
                    }
                }
            }
            if pass == 0 {
                for i in 1...520 {
                    for language in InterfaceLanguage.allCases { _ = language.bytes(Int64(i * 4_096)) }
                }
            }
        }
    }

    func testDetailTables() throws {
        let now = Date()
        var probes: [AllocationProbeRow] = []
        for i in 0...100 {
            let last: Date? = i == 0 ? nil : now.addingTimeInterval(Double(i))
            let next = now.addingTimeInterval(-Double(i))
            let row = AllocationProbeRow(path: "/fixture/item-\(i)", logical: UInt64(100 - i),
                                         allocated: UInt64(i), lastAttempt: last, nextAttempt: next,
                                         unreadable: i == 100)
            probes.append(row)
        }
        func ordered(_ field: AllocationProbeList.Column, ascending: Bool) -> [AllocationProbeRow] {
            AllocationProbeList.ordered(probes, by: .init(field: field, ascending: ascending))
        }
        guard ordered(.name, ascending: true) == probes,
              ordered(.logical, ascending: false) == probes,
              ordered(.allocated, ascending: false).prefix(80).last == probes[21],
              ordered(.last, ascending: false).last == probes[0],
              ordered(.last, ascending: true).first == probes[1],
              ordered(.next, ascending: true).first == probes[100],
              ordered(.status, ascending: false).first == probes[100] else {
            throw Failure("Probe sorting lost numeric, chronological or missing-value order")
        }
        let changes: [String: Int64] = ["/item-2": -90, "/item-10": 10, "/item-3": -5]
        var sort = FileListSort<ActivityBrowser.Column>(field: .magnitude, ascending: false)
        func values() -> [Int64] { ActivityBrowser.ordered(changes, by: sort).map(\.value) }
        guard values() == [-90, 10, -5] else { throw Failure("Default activity order changed") }
        sort.select(.change, ascendingFirst: false)
        guard values() == [10, -5, -90] else { throw Failure("Signed growth order") }
        sort.select(.change, ascendingFirst: false)
        guard values() == [-90, -5, 10] else { throw Failure("Signed shrinkage order") }
        sort.select(.name, ascendingFirst: true)
        guard values() == [-90, -5, 10] else { throw Failure("Activity name order") }
    }

    func testRapidMinimum() throws {
        guard RapidChangeThreshold.presets == [100, 250, 500, 1_000, 2_000],
              let threshold = RapidChangeThreshold(rawValue: 100),
              threshold.includes(100_000_000, direction: .growth),
              threshold.includes(-100_000_000, direction: .shrinkage),
              !threshold.includes(-100_000_000, direction: .growth),
              !threshold.includes(99_999_999, direction: .all),
              RapidChangeThreshold(rawValue: 0)?.includes(1, direction: .all) == true,
              RapidChangeThreshold(rawValue: 0)?.includes(0, direction: .all) == false,
              RapidChangeThreshold(rawValue: Int.max) == nil,
              MinimumMegabytes.parse(" 137 ") == 137,
              ["", "-1", "1.5", "1000000001", "1GB"].allSatisfy({ MinimumMegabytes.parse($0) == nil })
        else { throw Failure("Rapid change size threshold or custom input validation failed") }
    }

    func testDirectoryBatch() throws {
        let rows = [ItemKind.directory, .file, .symlink, .other].enumerated().map { index, kind in
            let item = FileMetadata(path: "/fixture/目录-\(index)", identity: .init(deviceID: -7, fileID: .max),
                                    physicalDeviceID: .max, kind: kind, logicalSize: 32, allocatedSize: 16,
                                    dataAllocatedSize: 12, linkCount: .max, cloneID: index == 1 ? 0 : nil,
                                    cloneReferenceCount: 3, flags: .max, extendedFlags: 42,
                                    modificationSeconds: -42, modificationNanoseconds: 33)
            return SearchResult(metadata: item, totals: index == 0 ?
                DirectoryTotals(logicalSize: 10, allocatedSize: 20, fileCount: 3, directoryCount: 4,
                                uniqueAllocatedSize: 5, freeableSize: 6) : nil)
        }
        let encoded = try JSONEncoder().encode(DailyDirectoryBatch(rows))
        let batch = try JSONDecoder().decode(DailyDirectoryBatch.self, from: encoded)
        guard try batch.unpack() == rows else { throw Failure("Directory batch changed metadata or totals") }
        var damaged = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        for bytes in [batch.fields.dropLast(), batch.fields + Data([0])] {
            damaged["fields"] = bytes.base64EncodedString()
            let invalid = try JSONDecoder().decode(DailyDirectoryBatch.self, from: JSONSerialization.data(withJSONObject: damaged))
            guard (try? invalid.unpack()) == nil else { throw Failure("Malformed directory batch accepted") }
        }
    }

    func testDaemonRegistration() throws {
        for old in [SMAppService.Status.notRegistered, .notFound, .enabled, .requiresApproval] {
            var status = old
            var calls = 0
            for _ in 0..<2 {
                try DailyConnection.ensureDaemon(status: { status }) {
                    calls += 1
                    status = .enabled
                }
            }
            guard calls == (old == .notRegistered || old == .notFound ? 1 : 0) else {
                throw Failure("Unexpected daemon registration count")
            }
        }
        var waiting = false
        try DailyConnection.ensureDaemon(status: { waiting ? .requiresApproval : .notRegistered }) {
            waiting = true
            throw ServiceFailure.disconnected
        }
        guard waiting else { throw Failure("Expected pending administrator approval") }
        do {
            try DailyConnection.ensureDaemon(status: { .notRegistered }) { throw ServiceFailure.disconnected }
            throw Failure("Registration failure was ignored")
        } catch ServiceFailure.disconnected {}
    }

    func testSpaceMapMinimum() throws {
        func row(_ id: UInt64, size: UInt64, kind: ItemKind = .file) -> SearchResult {
            let metadata = FileMetadata(path: "/fixture/\(id)", identity: FileIdentity(deviceID: 1, fileID: id),
                                        physicalDeviceID: 1, kind: kind, logicalSize: 1_000, allocatedSize: size,
                                        dataAllocatedSize: size, linkCount: 1, cloneID: nil, cloneReferenceCount: 1,
                                        flags: 0, extendedFlags: 0, modificationSeconds: 0, modificationNanoseconds: 0)
            let totals = kind == .directory ? DirectoryTotals(logicalSize: 1_000, allocatedSize: Int64(size),
                                                             fileCount: 1, directoryCount: 0, uniqueAllocatedSize: Int64(size)) : nil
            return SearchResult(metadata: metadata, totals: totals)
        }
        let rows = (0..<8).map { row(UInt64($0), size: UInt64(20 + $0)) }
            + [row(8, size: 10), row(9, size: 9), row(10, size: 0), row(11, size: 2, kind: .directory)]
        let filtered = SpaceMapSummary(rows: rows, minimumAllocated: 10)
        let unfiltered = SpaceMapSummary(rows: rows, minimumAllocated: 0)
        let allOtherRows = filtered.otherRows(includesHidden: true)
        guard filtered.visible.count == 9, filtered.hiddenCount == 3, filtered.hiddenAllocated == 11,
              filtered.otherAllocated == 41, filtered.otherCount == 5,
              filtered.otherRows(includesHidden: false).map(\.displayAllocatedSize) == [20, 10],
              allOtherRows.count == 5, allOtherRows.contains(where: { $0.metadata.kind == .directory }),
              unfiltered.visible.count == 12
        else { throw Failure("Display size threshold did not filter files and folders or changed the treemap totals") }
    }

    func testTitleBarTooltipsWithoutDiskAccess() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("space-helper-title-\(UUID().uuidString)")
        let watched = folder.appendingPathComponent("watched")
        try FileManager.default.createDirectory(at: watched, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let settings = folder.appendingPathComponent("settings.json")
        let previous = MonitoringCatalog(settingsURL: settings, migrateLegacyDefaults: false,
                                         diskAccessProbe: { .granted }, mountedDisks: { [.startup] })
        _ = try previous.addLocation(path: watched.path)
        let started = await previous.startFolderMonitoring()
        XCTAssertTrue(started)
        for save in previous.beginTermination() { try await save() }
        // Monitoring was requested, but it never started in this session.
        let catalog = MonitoringCatalog(settingsURL: settings, migrateLegacyDefaults: false, diskAccessProbe: { .denied },
                                        recheckDelay: .milliseconds(5), mountedDisks: { [.startup] })
        defer { catalog.prepareForTermination() }
        let status = await catalog.verifyDiskAccess()
        XCTAssertEqual(status, .denied)
        let model = try XCTUnwrap(catalog.currentModel)
        XCTAssertFalse(model.canBrowseIndex)

        let host = NSHostingView(rootView: MonitoringTitleActions(
            catalog: catalog, model: model, searchWidth: 300, addCustomLocation: {}, searchExpanded: false,
            searchFocusRequest: 0, expandSearch: {}, dismissSearch: {}
        ).environment(\.interfaceLanguage, .simplifiedChinese))
        host.frame = NSRect(x: 0, y: 0, width: 400, height: 40)
        host.layoutSubtreeIfNeeded()
        func tips(_ view: NSView) -> [String] { [view.toolTip].compactMap { $0 } + view.subviews.flatMap(tips) }
        let language = InterfaceLanguage.simplifiedChinese
        let warning = try XCTUnwrap(DiskAccessStatus.denied.failureMessage)
        XCTAssertEqual(Set(tips(host)), [language.text("监控未启动，暂时不能搜索"), language.text(warning),
                                         language.text("停止监控所有文件夹")])
    }

    func testChangeBarScale() {
        XCTAssertEqual(ChangeBar.fraction(0, scale: 0), 0)
        XCTAssertEqual(ChangeBar.fraction(5, scale: 0), 0)
        XCTAssertEqual(ChangeBar.fraction(500, scale: 2_000), 0.25)
        XCTAssertEqual(ChangeBar.fraction(-500, scale: 2_000), 0.25)
        XCTAssertEqual(ChangeBar.fraction(9_000, scale: 2_000), 1)
        XCTAssertEqual(ChangeBar.fraction(.min, scale: Int64.min.magnitude), 1)
    }

    func testBaselineCurve() {
        let points = [CGPoint(x: 0, y: 10), CGPoint(x: 10, y: 10), CGPoint(x: 20, y: 0), CGPoint(x: 40, y: 20)]
        let paths = BaselineCurve.paths(points, baseline: 10)
        XCTAssertEqual(paths[0]?.boundingRect, CGRect(x: 0, y: 10, width: 10, height: 0))
        XCTAssertEqual(paths[1]?.boundingRect, CGRect(x: 10, y: 0, width: 20, height: 10))
        XCTAssertEqual(paths[-1]?.boundingRect, CGRect(x: 30, y: 10, width: 10, height: 10))
        XCTAssertTrue(BaselineCurve.paths([], baseline: 10).isEmpty)
    }

    func testFileColumnWidths() throws {
        let columns = [FileColumn("allocated", 72), FileColumn("change", 68)]
        let preferred: [String: CGFloat] = ["allocated": 140]
        let normal = FileColumnWidths.fit(columns, preferences: preferred, available: 300)
        let narrow = FileColumnWidths.fit(columns, preferences: preferred, available: 100)
        let compact = FileColumnWidths.fit(columns, preferences: preferred, available: 40)
        guard normal.values == ["allocated": 140, "change": 68],
              narrow.values.values.allSatisfy({ $0 >= 28 }),
              abs(narrow.values.values.reduce(0, +) - 100) < 0.01,
              compact.values == ["allocated": 20, "change": 20]
        else { throw Failure("Invalid resizable table column layout") }
    }

    func testRestrictedGuidance() throws {
        let cases: [(DiskAccessStatus, Bool, Bool, Bool, Bool, Bool, RestrictedGuidance, MonitoringSettingsTarget?)] = [
            (.denied, true, true, true, false, false, .diskAccess, .diskAccess),
            (.granted, false, false, false, false, false, .background, .background),
            (.granted, true, false, false, false, false, .relaunch, .background),
            (.granted, true, true, true, true, false, .approval, nil),
            (.granted, true, true, false, false, false, .enable, .restricted),
            (.granted, true, true, true, false, true, .restore, .restricted),
            (.granted, true, true, true, false, false, .active, .restricted)
        ]
        for (access, requested, connected, enabled, pending, failed, expected, destination) in cases {
            let advice = RestrictedGuidance.resolve(access: access, requested: requested, connected: connected,
                                 enabled: enabled, pending: pending, failed: failed)
            guard advice == expected, advice.target == destination,
                  InterfaceLanguage.english.text(advice.message) != InterfaceLanguage.simplifiedChinese.text(advice.message)
            else { throw Failure("Unexpected restricted guidance for \(expected)") }
        }
    }

    func testWideAllocationOrder() throws {
        let mixedNames = ["file2", "File10", "résumé", "re\u{0301}sume\u{0301}", "目录12", "目录3", "Ａ", "a"]
        let wide = (0..<4_096).map { index in
            let name = mixedNames[index % mixedNames.count]
            let metadata = FileMetadata(
                path: "/wide-sort/" + name, identity: FileIdentity(deviceID: 1, fileID: UInt64(index + 1)),
                physicalDeviceID: 1, kind: .directory, logicalSize: 0, allocatedSize: 0, dataAllocatedSize: 0,
                linkCount: 1, cloneID: nil, cloneReferenceCount: 0, flags: 0, extendedFlags: 0,
                modificationSeconds: 1, modificationNanoseconds: 0
            )
            let totals = DirectoryTotals(
                logicalSize: Int64(index), allocatedSize: Int64((index / mixedNames.count) % 3),
                fileCount: 1, directoryCount: 0, uniqueAllocatedSize: Int64((index / mixedNames.count) % 3)
            )
            return SearchResult(metadata: metadata, totals: totals)
        }
        for ascending in [false, true] {
            let reference = [DirectorySort.allocated.comparator(ascending: ascending),
                             KeyPathComparator<SearchResult>(\.metadata.path)]
            let order = DirectoryRowOrder(comparators: reference, allocationAscending: ascending)
            let expected = wide.sorted(using: reference)
            guard order.sortedPage(wide) == expected else {
                throw Failure("Wide allocation sort changed localized path order or stable ties")
            }
            var local = wide
            _ = order.sort(&local, previous: [], priorOrder: nil)
            guard local == expected else { throw Failure("Local wide allocation order differs from remote") }
        }
    }
}
