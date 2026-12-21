import AppKit
import SwiftUI
import SpaceHelperCore

extension SelfTest {
    static func verifyTrendInspection() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let domain = start...(start + 100)
        let scale = TrendTimeScale(domain, width: 408, inset: 4)
        guard scale.date(-200) == start, scale.date(604) == start + 100,
              scale.date(scale.x(start + 57.25)) == start + 57.25,
              scale.range(from: 204, to: 208) == nil,
              scale.range(from: 204, to: 209) == (start + 50)...(start + 51.25),
              scale.range(from: 304, to: 44) == (start + 10)...(start + 75),
              scale.range(from: -80, to: 600) == domain,
              TrendTimeScale(domain, width: 4, inset: 4).range(from: 0, to: 40) == nil else {
            throw Failure("Invalid time mapping or reversed brush")
        }
        let samples = VolumeCapacityTrend(range: domain, segments: [
            [.init(date: start, occupiedBytes: 10, isInterpolated: true),
             .init(date: start + 1, occupiedBytes: 11), .init(date: start + 3, occupiedBytes: 12)],
            [.init(date: start + 98, occupiedBytes: 30)]
        ], complete: false)
        guard samples.observation(at: start, tolerance: 0.25) == nil,
              samples.observation(at: start + 2, tolerance: 1)?.occupiedBytes == 11,
              samples.observation(at: start + 50, tolerance: 200) == nil,
              samples.observation(at: start + 98, tolerance: 1)?.occupiedBytes == 30 else {
            throw Failure("A disk hit selected interpolation, a gap or the wrong observation")
        }
        var inspection = TrendInspection()
        inspection.selectingRange = true
        let range = (start + 40)...(start + 63)
        inspection.commit(.range(range), from: .directory, in: domain)
        let limits = inspection.limits(live: (start + 10)...(start + 70), earliest: start + 10)
        guard !inspection.selectingRange, inspection.hasRange, limits == domain,
              inspection.viewport.window(live: limits, earliest: limits.lowerBound) == domain else {
            throw Failure("Scope switch clipped a pinned inspection")
        }
        inspection.viewport.zoom(by: 2, anchor: 0.5, live: limits, earliest: start)
        inspection.viewport.pan(0.1, live: limits, earliest: start)
        guard inspection.selection == .range(range) else { throw Failure("Navigation moved the selected dates") }
        inspection.commit(.point(start + 41), from: .disk, in: domain)
        guard !inspection.hasRange, inspection.source == .disk else { throw Failure("Point retained an old brush") }
        inspection.reset()
        guard inspection.selection == nil, inspection.viewport.historical == nil, !inspection.selectingRange else {
            throw Failure("Return to live left a pinned chart")
        }
        print("TREND_INSPECTION PASS (hit tests, clipping, reverse range, scope switch, zoom, pan, reset)")
    }

    // Exercise SwiftUI recognizers in an isolated window without sending
    // input to the foreground application or moving the system pointer.
    static func verifyChartGestures() async throws {
        let start = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down) - 50)
        let domain = start...(start + 100)
        let scale = TrendTimeScale(domain, width: 408, inset: 4)
        let trend = VolumeCapacityTrend(range: domain, segments: [[.init(date: start + 50, occupiedBytes: 100)]],
                                        complete: true)
        let bounds = NSRect(x: 0, y: 0, width: 408, height: 160)
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var state = TrendInspection()
        let binding = Binding(get: { state }, set: { state = $0 })
        func plot(_ scope: DashboardStorageScope) -> some View {
            Color.blue.modifier(TrendPlotInteraction(inspection: binding, source: scope, scale: scale,
                limits: (start - 200)...(start + 100), presented: state.selection,
                sample: trend.observation, sampleDate: \.date) { _ in EmptyView() })
                .frame(width: bounds.width, height: bounds.height)
        }
        let host = NSHostingView(rootView: plot(.disk))
        window.contentView = host
        window.alphaValue = 0
        window.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(60))
        host.frame = bounds
        host.layoutSubtreeIfNeeded()
        func send(_ type: NSEvent.EventType, _ x: CGFloat) throws {
            guard let event = NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: 80), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else {
                throw Failure("Could not create local chart event")
            }
            window.sendEvent(event)
            window.contentView?.layoutSubtreeIfNeeded()
        }
        try send(.leftMouseDown, 206)
        try send(.leftMouseUp, 206)
        await Task.yield()
        guard state.selection == .point(start + 50), state.source == .disk else {
            throw Failure("Hosted disk click did not snap to its observation")
        }
        state.selectingRange = true
        host.rootView = plot(.directory)
        host.layoutSubtreeIfNeeded()
        try send(.leftMouseDown, 304)
        try send(.leftMouseDragged, 84)
        try send(.leftMouseUp, 44)
        await Task.yield()
        guard state.selection == .range((start + 10)...(start + 75)), state.source == .directory,
              !state.selectingRange else { throw Failure("Hosted reverse brush did not replace the point") }
        let prior = state.selection
        try send(.leftMouseDown, 104)
        try send(.leftMouseDragged, 204)
        try send(.leftMouseUp, 204)
        await Task.yield()
        guard state.selection == prior, state.viewport.historical?.lowerBound == start - 25 else {
            throw Failure("Hosted pan acted as a click or changed the selection")
        }
        // Mount both production views with their normal time axes, zoom
        // recognizers and scroll containers. No sampler or file monitor runs.
        func mount<V: View>(_ content: V) async throws {
            let chart = NSHostingView(rootView: ScrollView { content }.frame(width: bounds.width, height: bounds.height))
            window.contentView = chart
            chart.frame = bounds
            chart.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
        }
        let fixture = URL(fileURLWithPath: "/fixture")
        let history = VolumeHistoryModel(diagnostics: VolumeDiagnostics(url: fixture.appendingPathComponent("volume.log"),
                                                                       historyDirectory: fixture))
        let latest = VolumeCapacitySample(date: start + 100, available: 50, used: [:], capacity: 150)
        let report = VolumeCapacityReport(from: start, latest: latest, latestOccupiedBytes: 100, occupiedChange: nil,
                                          availableChange: nil, usedChanges: [:], segments: trend.segments, complete: false)
        state.reset()
        try await mount(VolumeUsageSection(liveReport: report, history: history, plotHeight: 110,
                                           initialMB: nil, inspection: binding, presented: nil, selectedReport: nil))
        try send(.leftMouseDown, 206)
        try send(.leftMouseUp, 206)
        await Task.yield()
        guard state.selection == .point(start + 50), state.source == .disk else {
            throw Failure("Volume chart lost a click in the scroll container")
        }
        let (queries, _) = try directoryFixture(start: start, end: start + 100)
        guard let minimum = RapidChangeThreshold(rawValue: 0) else { throw Failure("Missing change threshold") }
        let filters = DirectoryAnalysisFilters(settings: .init(), threshold: minimum, direction: .all)
        let query = TimelineQuery(queries: queries, readVolume: { from, through in
            let sample = VolumeCapacitySample(date: through ?? from, available: 50, used: [:], capacity: 150)
            return VolumeCapacityReport(from: from, latest: sample, latestOccupiedBytes: 100,
                                        occupiedChange: nil, availableChange: nil, usedChanges: [:],
                                        segments: [], complete: true)
        }, diskOnly: false, interval: nil, liveDirectory: "/r", now: start + 100, filters: filters, previous: nil)
        func request() throws -> TimelineRequest {
            guard let selection = state.selection else { throw Failure("Gesture lost its selection") }
            return TimelineRequest(selection: selection, directory: "/r", identity: ["gesture"], source: state.source)
        }
        let point = await query.load(try request())
        guard point.diskReport?.latest.date == start + 50, point.page?.at == start + 50 else {
            throw Failure("Disk click failed to update the directory page and volume report")
        }
        let model = IndexViewModel(snapshotURL: fixture.appendingPathComponent("index.shidx"))
        state.selectingRange = true
        try await mount(TrendView(model: model, plotHeight: 110, initialMB: nil, inspection: binding,
                                  presentedInspection: state.selection) { Text("Test") })
        try send(.leftMouseDown, 104)
        try send(.leftMouseDragged, 244)
        try send(.leftMouseUp, 304)
        await Task.yield()
        guard state.selection == .range((start + 25)...(start + 75)), state.source == .directory else {
            throw Failure("Folder chart lost the disk viewport or failed to select a range")
        }
        let brush = try request()
        let selected = await query.load(brush)
        // The frozen read is at +101. Second detail begins at +42.
        // Preserve the requested brush but present the same available
        // interval in every panel, including the disk report.
        guard !point.matches(brush), selected.matches(brush),
              selected.effectiveSelection == .range((start + 42)...(start + 75)),
              selected.diskReport?.from == start + 42, selected.diskReport?.latest.date == start + 75,
              selected.page?.change?.net == -200, selected.analysis?.value.net == -200,
              case .directory(300) = selected.occupancy,
              let page = selected.page, let id = page.analysisID else {
            throw Failure("Native brush did not replace the disk point across linked panels")
        }
        let table = HistoricalTableQuery(snapshot: id, directory: "/r", interval: nil, rapid: true,
                                         threshold: minimum, direction: .all, depth: .deepest, sort: .init())
        let rows = try await table.load(page: page, queries: queries)
        state.reset()
        guard rows.map(\.delta) == [-400, 200], !selected.matches(nil), state.selection == nil else {
            throw Failure("Rapid table used a different interval or the selection survived reset")
        }
        print("TREND_NATIVE_LINKAGE PASS (disk click, folder brush, volume, occupancy, directory, tree, rapid rows, reset)")
        print("TREND_GESTURES PASS (native click, reversed brush, pan, disk and folder plots in scroll views)")
    }
}

extension SelfTest {
    static func verifyLinkedSelection(_ queries: DirectoryQueries, start: Date, end: Date,
                                      minimum: RapidChangeThreshold) async throws {
        let filters = DirectoryAnalysisFilters(settings: .init(), threshold: minimum, direction: .all)
        var windows: [(Date, Date?)] = []
        let query = TimelineQuery(queries: queries, readVolume: { from, through in
            windows.append((from, through))
            let sample = VolumeCapacitySample(date: through ?? from, available: 75, used: [:], capacity: 100)
            return VolumeCapacityReport(from: from, latest: sample, latestOccupiedBytes: 25,
                                        occupiedChange: nil, availableChange: nil, usedChanges: [:],
                                        segments: [], complete: false)
        }, diskOnly: false, interval: nil, liveDirectory: "/r", now: end + 1, filters: filters, previous: nil)
        let request = TimelineRequest(selection: .range((start + 0.2)...(end + 0.4)), directory: "/r",
                                      identity: ["test"], source: .directory)
        let linked = await query.load(request)
        guard linked.matches(request), !linked.matches(nil),
              linked.effectiveSelection == .range((start + 1)...end),
              windows.last?.0 == start + 1, windows.last?.1 == end, linked.diskReport?.latest.date == end,
              linked.page?.change?.net == -200, linked.analysis?.value.net == -200,
              case .directory(let bytes) = linked.occupancy, bytes == 300 else {
            throw Failure("Selected range did not update capacity, directory, map and tree together")
        }
        let point = end - 0.25
        let next = TimelineRequest(selection: .point(point), directory: "/r/a", identity: ["test"], source: .disk)
        let child = await query.load(next)
        guard !linked.matches(next), child.matches(next), child.effectiveSelection == .point(point),
              windows.last?.0 == point, windows.last?.1 == nil, child.diskReport?.latest.date == point,
              child.page?.directory.path == "/r/a", child.page?.at == end - 1, child.trend != nil,
              child.page?.change?.net == child.analysis?.value.net else {
            throw Failure("Disk point lost precision or reused the live directory while drilling down")
        }
        let other = TimelineRequest(selection: next.selection, directory: next.directory, identity: ["other"], source: .disk)
        guard !child.matches(other) else { throw Failure("Accepted a result from another location") }
        print("TREND_LINKAGE PASS (effective range, disk point, metrics, map, tree, drill-down, stale requests)")
    }
}
