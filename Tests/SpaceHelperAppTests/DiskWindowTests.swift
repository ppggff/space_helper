import AppKit
import SwiftUI
import XCTest
@testable import SpaceHelperApp
@testable import SpaceHelperCore
@testable import SpaceHelperEngine

@MainActor
final class DiskWindowTests: DiskImageTestCase {
    func testAddLocationSheetFitsRootAndTypedPaths() async throws {
        _ = NSApplication.shared
        try await AddMonitoringLocationButton.checkSheetSizing()
    }

    func testSelectOnlyOneDiskBeforeSavingTheTypedRoot() async throws {
        _ = NSApplication.shared
        let first = MountedDisk(path: "/Volumes/Example A", name: "Example A", volumeUUID: UUID().uuidString)
        let second = MountedDisk(path: "/Volumes/Example B", name: "Example B", volumeUUID: UUID().uuidString)
        let catalog = MonitoringCatalog(settingsURL: settings, migrateLegacyDefaults: false, diskAccessProbe: { .denied },
                                        mountedDisks: { [.startup, first, second] })
        func sheet(_ path: String? = nil) -> some View {
            AddMonitoringLocationView(catalog: catalog, selectAfterAdding: true, path: path)
                .environment(\.interfaceLanguage, .simplifiedChinese)
        }
        let size = NSHostingView(rootView: sheet("/")).fittingSize
        let host = NSHostingView(rootView: sheet().frame(width: size.width, height: size.height, alignment: .topLeading).background(.background))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }

        func descendants(_ view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + descendants($0) }
        }
        func click(_ point: CGPoint) async throws {
            for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: host.convert(point, to: nil),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
                window.sendEvent(event)
            }
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
        }
        let ready = await eventually(3) {
            host.layoutSubtreeIfNeeded()
            return descendants(host).contains { ($0 as? NSTextField)?.isEnabled == true }
        }
        XCTAssertTrue(ready)
        let field = try XCTUnwrap(descendants(host).compactMap { $0 as? NSTextField }.first { $0.isEnabled })
        field.stringValue = "/"
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        let shown = await eventually(3) { descendants(host).contains { $0 is NSScrollView } }
        XCTAssertTrue(shown)
        host.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(descendants(host).compactMap { $0 as? NSScrollView }.first)
        let rows = host.convert(scroll.bounds, from: scroll)
        // Both start unchecked. Select just A in the draft.
        try await click(CGPoint(x: rows.minX + 10, y: rows.minY + rows.height * 0.3))
        XCTAssertTrue(catalog.fileLocations.isEmpty)
        try await click(CGPoint(x: size.width - 54, y: size.height - 37))
        let persisted = try JSONDecoder().decode(StoredMonitoringSettings.self, from: Data(contentsOf: settings))
        let saved = try XCTUnwrap(persisted.locations.first { $0.kind == .customDirectory })
        XCTAssertEqual(saved.path, "/")
        XCTAssertEqual(saved.monitoredDisks, [try XCTUnwrap(first.volumeUUID)])
        XCTAssertNil(saved.excludedDisks)
        XCTAssertEqual(catalog.includedLocations.map(\.path), [first.path])
        XCTAssertFalse(catalog.fileMonitoringRequested)
        try await close(catalog)
    }

    func testDiskReadingsInAWindow() async throws {
        _ = NSApplication.shared
        let now = Date()
        let root = base.appendingPathComponent("Example")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let disk = MountedDisk(path: root.path + "/Backup", name: "A long name for a removable backup drive", volumeUUID: UUID().uuidString)
        let catalog = MonitoringCatalog(settingsURL: settings, migrateLegacyDefaults: false, diskAccessProbe: { .granted },
                                        mountedDisks: { [.startup, disk] })
        let id = try catalog.addLocation(path: root.path, diskOptions: .monitoring(try XCTUnwrap(disk.volumeUUID)))
        let model = try XCTUnwrap(catalog.model(for: id))
        let readings = catalog.disks(of: catalog.selectedLocation, at: root.path)
        let second = try XCTUnwrap(readings.others.first)
        let all = [readings.own, second]
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 690), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderFrontRegardless()
        defer { window.close() }
        func render<V: View>(_ view: V, _ label: String, width: CGFloat, height: CGFloat, wait: Int = 100) async throws {
            let host = NSHostingView(rootView: view.frame(width: width, height: height).background(.background))
            window.setContentSize(NSSize(width: width, height: height))
            window.contentView = host
            try await Task.sleep(for: .milliseconds(wait))
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            XCTAssertEqual(host.bounds.size.width, width, accuracy: 1, label)
            if let directory = ProcessInfo.processInfo.environment["SPACE_TEST_DISK_RENDER"] {
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent(label + ".png"))
            }
        }
        for (index, reading) in all.enumerated() {
            let history = VolumeHistory(directory: base.appendingPathComponent("samples-\(index)"), retentionDays: 7, now: now)
            for i in 0...6 {
                let used = Int64(100 + index * 30 + (index == 0 ? i : -i)) * 1_000_000_000
                history.record(.init(date: now - Double(60 - i * 10), available: 1_000_000_000_000 - used,
                                     used: [reading.path: used], capacity: 1_000_000_000_000))
            }
            reading.history.update(history.reports(at: try XCTUnwrap(history.newestSample)), historyStart: now - 60)
        }
        XCTAssertEqual(catalog.counting(readings.others, model: model).isOffered, true)
        for language in [InterfaceLanguage.simplifiedChinese, .english] {
            for scale in InterfaceScale.allCases {
                let metric = DiskAvailabilityMetric(disk: readings.own, others: readings.others,
                                                    history: readings.own.history, model: model, showInPanels: {})
                let single = DiskAvailabilityMetric(disk: readings.own, others: [], history: readings.own.history,
                                                    model: model, showInPanels: {})
                func fitted<V: View>(_ view: V) -> CGFloat {
                    NSHostingView(rootView: view.frame(width: scale.points(175))
                        .environment(\.interfaceScale, scale).environment(\.interfaceLanguage, language)).fittingSize.height
                }
                XCTAssertEqual(fitted(metric), fitted(single), accuracy: 1, "\(language) \(scale)")
                let button = DiskCurveMenu(disks: all, choice: .constant(.disk(second.id)))
                    .environment(\.interfaceScale, scale).environment(\.interfaceLanguage, language)
                let buttonSize = NSHostingView(rootView: button).fittingSize
                XCTAssertLessThanOrEqual(buttonSize.width, scale.points(26), "\(language) \(scale)")
                XCTAssertLessThanOrEqual(buttonSize.height, scale.points(22), "\(language) \(scale)")
                try await render(metric.environment(\.interfaceLanguage, language).environment(\.interfaceScale, scale),
                                 "metric-\(language.rawValue)-\(scale.rawValue)", width: scale.points(175).rounded(),
                                 height: scale.points(78).rounded(), wait: 35)

                // A popover inherits the window's regular controls unless it
                // explicitly adopts the compact controls used in the panels.
                let list = DiskList(own: readings.own, others: readings.others, model: model, showInPanels: {})
                    .environment(\.interfaceLanguage, language).environment(\.interfaceScale, scale)
                let expected = NSHostingView(rootView: list.scalePanelPopover(scale)).fittingSize
                let actual = NSHostingView(rootView: list.controlSize(scale.regularControl)).fittingSize
                XCTAssertEqual(actual.height, expected.height, accuracy: 1, "Disk popover \(language) \(scale)")
                if ProcessInfo.processInfo.environment["SPACE_TEST_DISK_RENDER"] != nil {
                    try await render(list.controlSize(scale.regularControl), "disk-list-\(language.rawValue)-\(scale.rawValue)",
                                     width: actual.width, height: actual.height, wait: 35)
                }
            }
            let sheet = AddMonitoringLocationView(catalog: catalog, selectAfterAdding: true, path: "/")
                .environment(\.interfaceLanguage, language)
            let sheetSize = NSHostingView(rootView: sheet).fittingSize
            try await render(sheet, "root-\(language.rawValue)", width: sheetSize.width, height: sheetSize.height)
            XCTAssertEqual(catalog.fileLocations.map(\.id), [id])
            let chart = DiskCapacityChart(disks: all, interval: .minute, plotHeight: 180, initialMB: nil,
                                          choice: .constant(.all), inspection: .constant(.init()), presented: nil, selectedReports: [:])
            try await render(chart.environment(\.interfaceLanguage, language), "all-\(language.rawValue)", width: 440, height: 330)
            let external = DiskCapacityChart(disks: all, interval: .minute, plotHeight: 180, initialMB: nil,
                                             choice: .constant(.disk(second.id)), inspection: .constant(.init()),
                                             presented: nil, selectedReports: [:])
            let ownOnly = DiskCapacityChart(disks: [readings.own], interval: .minute, plotHeight: 180, initialMB: nil,
                                            choice: .constant(.own), inspection: .constant(.init()), presented: nil, selectedReports: [:])
            // The picker shares the summary row instead of taking a row of its own.
            XCTAssertEqual(NSHostingView(rootView: external.frame(width: 340)).fittingSize.height,
                           NSHostingView(rootView: ownOnly.frame(width: 340)).fittingSize.height, accuracy: 1)
            try await render(external.environment(\.interfaceLanguage, language), "external-\(language.rawValue)", width: 340, height: 250)
            for pane in DashboardPane.allCases { catalog.dashboardView[pane] = .disk }
            model.includesOtherDisks = true
            let view = ContentView(catalog: catalog, model: model, openSettings: { _ in })
            try await render(view.environment(\.interfaceLanguage, language), "dashboard-\(language.rawValue)", width: 980, height: 640, wait: 350)
        }
        window.contentView = nil
        try await close(catalog)
    }
}
