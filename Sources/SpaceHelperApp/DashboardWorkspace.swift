import AppKit
import Combine
import CoreTransferable
import SwiftUI
import SpaceHelperCore
import UniformTypeIdentifiers

enum DashboardPane: String, Codable, CaseIterable, Transferable {
    case directory, map, changes

    private static let dragType = UTType(exportedAs: "com.spacehelper.dashboard-pane")

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(contentType: dragType) { pane in
            Data(pane.rawValue.utf8)
        } importing: { data in
            guard let pane = DashboardPane(rawValue: String(decoding: data, as: UTF8.self)) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return pane
        }
    }

    func dragProvider() -> NSItemProvider {
        let data = Data(rawValue.utf8)
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: Self.dragType.identifier, visibility: .ownProcess) { completion in
            completion(data, nil)
            return nil
        }
        return provider
    }

    var title: String {
        switch self {
        case .directory: return "目录列表"
        case .map: return "空间分布"
        case .changes: return "实时变化"
        }
    }
}

enum DashboardSide: String, Codable, CaseIterable, Identifiable {
    case top = "上方", bottom = "下方", left = "左侧", right = "右侧"

    var id: Self { self }
    var axis: Axis { self == .left || self == .right ? .horizontal : .vertical }
    var primaryFirst: Bool { self == .left || self == .top }

    var opposite: Self {
        switch self {
        case .top: return .bottom
        case .bottom: return .top
        case .left: return .right
        case .right: return .left
        }
    }

    var alignment: Alignment {
        switch self {
        case .top: return .top
        case .bottom: return .bottom
        case .left: return .leading
        case .right: return .trailing
        }
    }
}

struct DashboardViewPreferences: Codable, Equatable {
    var directoryMode = DirectoryTableMode.contents
    var rapidChangeDirection = RapidChangeDirection.all
    private var rapidDepth: RapidDepth?
    var rapidChangeDepth: RapidDepth {
        get { rapidDepth ?? .smart }
        set { rapidDepth = newValue == .smart ? nil : newValue }
    }
    var rapidChangeSort = RapidChangeSort()
    private var treeSort: RapidChangeSort?
    var analysisSort: RapidChangeSort {
        get { treeSort ?? RapidChangeSort() }
        set { treeSort = newValue }
    }
    private var stableAxis: Bool?
    var stableTrendAxis: Bool {
        get { stableAxis ?? true }
        set { stableAxis = newValue ? nil : false }
    }
    // Missing values keep old settings readable. Zero explicitly requests automatic scaling.
    private var folderAxisMB: Int?
    private var diskAxisMB: Int?
    var folderRangeMB: Int {
        get { TrendAxisRange.folder.validated(folderAxisMB) }
        set { folderAxisMB = newValue == TrendAxisRange.folder.standard ? nil : newValue }
    }
    var diskRangeMB: Int {
        get { TrendAxisRange.disk.validated(diskAxisMB) }
        set { diskAxisMB = newValue == TrendAxisRange.disk.standard ? nil : newValue }
    }

    // Some saved layouts predate the individual panel controls.
    private var storageScopes: [DashboardPane: DashboardStorageScope]?

    subscript(pane: DashboardPane) -> DashboardStorageScope {
        get { storageScopes?[pane] ?? (pane == .changes ? .disk : .directory) }
        set {
            if storageScopes == nil { storageScopes = [:] }
            storageScopes?[pane] = newValue
        }
    }
}

struct DashboardArrangement: Codable, Equatable {
    var primary: DashboardPane = .directory
    var side: DashboardSide = .bottom
    var reverseSecondary = false
    var primaryShare: Double?
    var secondaryShare: Double?

    var secondary: [DashboardPane] {
        let remaining = DashboardPane.allCases.filter { $0 != primary }
        return reverseSecondary ? Array(remaining.reversed()) : remaining
    }

    mutating func move(_ source: DashboardPane, to target: DashboardPane, edge: DashboardSide?) {
        if let edge {
            if source != primary { move(source, to: primary, edge: nil) }
            side = edge
            return
        }
        guard source != target else { return }
        if source == primary || target == primary {
            let next = source == primary ? target : source
            let first = secondary[0] == next ? primary : secondary[0]
            primary = next
            reverseSecondary = DashboardPane.allCases.first { $0 != next } != first
        } else {
            reverseSecondary.toggle()
        }
    }

    mutating func group(_ source: DashboardPane, beside target: DashboardPane, placement: DashboardSide) {
        guard source != target,
              let other = DashboardPane.allCases.first(where: { $0 != source && $0 != target }) else { return }
        let pairSide = if side.axis != placement.axis {
            target == primary ? side : side.opposite
        } else {
            placement.axis == .vertical ? DashboardSide.right : DashboardSide.bottom
        }
        primary = other
        side = pairSide.opposite
        let first = placement.primaryFirst ? source : target
        reverseSecondary = DashboardPane.allCases.first { $0 != other } != first
    }
}

struct DashboardDragHandle {
    let begin: () -> NSItemProvider
}

private struct DashboardDragHandleKey: EnvironmentKey {
    static let defaultValue: DashboardDragHandle? = nil
}

extension EnvironmentValues {
    var dashboardDragHandle: DashboardDragHandle? {
        get { self[DashboardDragHandleKey.self] }
        set { self[DashboardDragHandleKey.self] = newValue }
    }
}

struct DashboardWorkspace<Pane: View>: View {
    @Binding var arrangement: DashboardArrangement
    @ViewBuilder var pane: (DashboardPane, AnyPublisher<DirectorySwipeUpdate, Never>) -> Pane
    @State private var dragSource: DashboardPane?
    @State private var swipeEvents = PassthroughSubject<DashboardSwipeEvent, Never>()
    @State private var trendChartInput = TrendChartInput()

    var body: some View {
        let sides = arrangement.secondary
        let axis = arrangement.side.axis
        let primaryFirst = arrangement.side.primaryFirst
        let first = Binding(get: {
            let fraction = arrangement.primaryShare ?? 0.58
            return primaryFirst ? fraction : 1 - fraction
        }, set: {
            arrangement.primaryShare = primaryFirst ? $0 : 1 - $0
        })
        let secondaryShare = Binding(get: { arrangement.secondaryShare ?? 0.5 }, set: { arrangement.secondaryShare = $0 })
        let secondary = DashboardSplit(axis: axis == .horizontal ? .vertical : .horizontal, fraction: secondaryShare) {
            target(sides[0])
        } second: {
            target(sides[1])
        }
        DashboardSplit(axis: axis, fraction: first) {
            if primaryFirst { target(arrangement.primary) } else { secondary }
        } second: {
            if primaryFirst { secondary } else { target(arrangement.primary) }
        }
        .overlay(alignment: .top) { edge(.top).frame(height: 8) }
        .overlay(alignment: .bottom) { edge(.bottom).frame(height: 8) }
        .overlay(alignment: .leading) { edge(.left).frame(width: 8).padding(.vertical, 8) }
        .overlay(alignment: .trailing) { edge(.right).frame(width: 8).padding(.vertical, 8) }
        .environment(\.trendChartInput, trendChartInput)
        .backgroundPreferenceValue(DashboardSwipeFrames.self) { anchors in
            GeometryReader { geometry in
                DashboardSwipeInput(frames: anchors.mapValues { geometry[$0] }, chartInput: trendChartInput,
                                    report: swipeEvents.send)
                    .frame(width: geometry.size.width, height: geometry.size.height)
            }
        }
    }

    private func target(_ type: DashboardPane) -> some View {
        let handle = DashboardDragHandle {
            dragSource = type
            return type.dragProvider()
        }
        return DashboardDropPane(
            dragSource: dragSource == type ? nil : dragSource,
            proposal: { source, zone in
                proposal { layout in
                    if let placement = zone.placement {
                        layout.group(source, beside: type, placement: placement)
                    } else {
                        layout.move(source, to: type, edge: nil)
                    }
                }
            },
            perform: apply
        ) {
            pane(type, swipeEvents.filter { $0.pane == type }.map(\.update).eraseToAnyPublisher())
                .environment(\.dashboardDragHandle, handle)
        }
        .anchorPreference(key: DashboardSwipeFrames.self, value: .bounds) { [type: $0] }
    }

    private func edge(_ side: DashboardSide) -> some View {
        let edgeProposal: (DashboardPane) -> DashboardArrangement? = { source in
            proposal { layout in layout.move(source, to: layout.primary, edge: side) }
        }
        return DashboardDropEdge(available: dragSource.flatMap(edgeProposal) != nil) { source in
            apply(edgeProposal(source))
        }
    }

    private func proposal(_ change: (inout DashboardArrangement) -> Void) -> DashboardArrangement? {
        var updated = arrangement
        change(&updated)
        return updated == arrangement ? nil : updated
    }

    private func apply(_ updated: DashboardArrangement?) -> Bool {
        dragSource = nil
        guard let updated else { return false }
        withAnimation(.easeInOut(duration: 0.18)) { arrangement = updated }
        return true
    }
}

private struct DashboardSwipeFrames: PreferenceKey {
    static let defaultValue: [DashboardPane: Anchor<CGRect>] = [:]

    static func reduce(value: inout [DashboardPane: Anchor<CGRect>],
                       nextValue: () -> [DashboardPane: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

private struct DashboardDropZone: Equatable {
    var placement: DashboardSide?

    var title: String.LocalizationValue {
        switch placement {
        case .top: return "叠放在上方"
        case .bottom: return "叠放在下方"
        case .left: return "并排放在左侧"
        case .right: return "并排放在右侧"
        case nil: return "交换位置"
        }
    }

    init(at point: CGPoint, in size: CGSize, header: CGFloat) {
        guard point.y > header, size.width > 0, size.height > header else { return }
        let x = point.x / size.width
        let y = (point.y - header) / (size.height - header)
        let edges: [(DashboardSide, CGFloat)] = [(.left, x), (.right, 1 - x), (.top, y), (.bottom, 1 - y)]
        placement = edges.min { $0.1 < $1.1 }.flatMap { $0.1 < 0.24 ? $0.0 : nil }
    }
}

private struct DashboardDropPane<Content: View>: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let dragSource: DashboardPane?
    let proposal: (DashboardPane, DashboardDropZone) -> DashboardArrangement?
    let perform: (DashboardArrangement?) -> Bool
    @ViewBuilder var content: Content
    @State private var targeted = false
    @State private var previewZone: DashboardDropZone?

    var body: some View {
        GeometryReader { geometry in
            content
                .background {
                    DashboardDropPointer(active: targeted && dragSource != nil) { point in
                        let zone = DashboardDropZone(at: point, in: geometry.size, header: zoom.points(DashboardPanelMetrics.headerHeight))
                        if previewZone != zone { previewZone = zone }
                    }
                }
                .overlay {
                    if targeted, let dragSource, let previewZone, proposal(dragSource, previewZone) != nil {
                        preview(previewZone, size: geometry.size)
                            .allowsHitTesting(false)
                    }
                }
                .dropDestination(for: DashboardPane.self) { items, point in
                    guard let source = items.first else { return false }
                    return perform(proposal(source, DashboardDropZone(at: point, in: geometry.size, header: zoom.points(DashboardPanelMetrics.headerHeight))))
                } isTargeted: { hovering in
                    targeted = hovering
                    if !hovering { previewZone = nil }
                }
        }
    }

    private func preview(_ zone: DashboardDropZone, size: CGSize) -> some View {
        let height = max(0, size.height - zoom.points(DashboardPanelMetrics.headerHeight))
        let horizontal = zone.placement?.axis == .horizontal
        let vertical = zone.placement?.axis == .vertical
        return RoundedRectangle(cornerRadius: 6)
            .fill(Color.accentColor.opacity(0.16))
            .overlay {
                RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor.opacity(0.7), lineWidth: 2)
            }
            .overlay {
                Text(language.text(zone.title)).font(zoom.caption.weight(.semibold))
                    .padding(.horizontal, zoom.points(6)).padding(.vertical, zoom.points(4))
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 5))
            }
            .frame(width: size.width * (horizontal ? 0.42 : 1),
                   height: height * (vertical ? 0.42 : 1))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: zone.placement?.alignment ?? .center)
            .padding(.top, DashboardPanelMetrics.headerHeight)
            .accessibilityHidden(true)
    }
}

// Native drag sessions can suppress ordinary hover events. Track only the
// current drop target and let SwiftUI deliver the actual drop coordinates.
private struct DashboardDropPointer: NSViewRepresentable {
    let active: Bool
    let sample: (CGPoint) -> Void

    func makeNSView(context: Context) -> Tracker { Tracker() }

    func updateNSView(_ view: Tracker, context: Context) {
        view.sample = sample
        view.setTracking(active)
    }

    final class Tracker: NSView {
        var sample: (CGPoint) -> Void = { _ in }
        private var timer: Timer?

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func setTracking(_ active: Bool) {
            if !active {
                timer?.invalidate()
                timer = nil
            } else if timer == nil {
                let timer = Timer(timeInterval: 0.04, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, let window = self.window else { return }
                        self.sample(self.convert(window.mouseLocationOutsideOfEventStream, from: nil))
                    }
                }
                RunLoop.main.add(timer, forMode: .common)
                self.timer = timer
            }
        }

        deinit { timer?.invalidate() }
    }
}

private struct DashboardDropEdge: View {
    let available: Bool
    let move: (DashboardPane) -> Bool
    @State private var targeted = false

    var body: some View {
        Rectangle().fill(targeted && available ? Color.accentColor.opacity(0.5) : Color.clear)
            .contentShape(Rectangle())
            .dropDestination(for: DashboardPane.self) { items, _ in
                items.first.map(move) ?? false
            } isTargeted: { targeted = $0 }
    }
}

private struct DashboardSplit<First: View, Second: View>: View {
    @Environment(\.interfaceLanguage) private var language
    @Environment(\.displayScale) private var displayScale
    let axis: Axis
    @Binding var fraction: Double
    @ViewBuilder var first: First
    @ViewBuilder var second: Second
    @State private var dragStart: Double?
    @State private var dragFraction: Double?
    @State private var hovering = false
    @Environment(\.interfaceScale) private var zoom
    private var spacing: CGFloat { zoom.points(8) }

    var body: some View {
        GeometryReader { geometry in
            let horizontal = axis == .horizontal
            let available = max(0, (horizontal ? geometry.size.width : geometry.size.height) - spacing)
            let minShare = Double(min(0.45, zoom.points(horizontal ? 210 : 148) / max(1, available)))
            let clamped = min(1 - minShare, max(minShare, dragFraction ?? fraction))
            // At fractional split positions, text and symbols can round to different pixel rows.
            let firstLength = min(available, (available * clamped * displayScale).rounded() / displayScale)
            let secondLength = available - firstLength
            let layout = horizontal ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                first.frame(width: horizontal ? firstLength : nil,
                            height: horizontal ? nil : firstLength)
                Rectangle().fill(.clear)
                    .overlay {
                        Capsule().fill(hovering || dragStart != nil ? Color.accentColor.opacity(0.55) : Color.secondary.opacity(0.34))
                            .frame(width: horizontal ? 2 : zoom.points(26), height: horizontal ? zoom.points(26) : 2)
                    }
                    .frame(width: horizontal ? spacing : nil, height: horizontal ? nil : spacing)
                    .frame(maxWidth: horizontal ? nil : .infinity, maxHeight: horizontal ? .infinity : nil)
                    .contentShape(Rectangle())
                    .onHover { hovering = $0 }
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                        .onChanged { value in
                            let origin = dragStart ?? clamped
                            dragStart = origin
                            let delta = horizontal ? value.translation.width : value.translation.height
                            dragFraction = min(1 - minShare, max(minShare, origin + delta / max(1, available)))
                        }
                        .onEnded { _ in
                            if let dragFraction { fraction = dragFraction }
                            dragStart = nil
                            dragFraction = nil
                        })
                    .accessibilityLabel(language.text("调整面板大小"))
                    .accessibilityAdjustableAction { direction in
                        fraction = min(1 - minShare, max(minShare, clamped + (direction == .increment ? 0.05 : -0.05)))
                    }
                second.frame(width: horizontal ? secondLength : nil,
                             height: horizontal ? nil : secondLength)
            }
        }
    }
}

struct BrowseButtonStyle: ButtonStyle {
    var selected = false
    var tint: Color = .accentColor

    func makeBody(configuration: Configuration) -> some View {
        HoverLabel(label: configuration.label, selected: selected, pressed: configuration.isPressed, tint: tint)
    }

    private struct HoverLabel<Label: View>: View {
        let label: Label
        let selected: Bool
        let pressed: Bool
        let tint: Color
        @State private var hovering = false

        var body: some View {
            label.contentShape(Rectangle())
                .background(tint.opacity(selected || pressed ? 0.19 : hovering ? 0.11 : 0),
                            in: RoundedRectangle(cornerRadius: 5))
                .onHover { hovering = $0 }
        }
    }
}

// A second mouse-up can land on a newly published row after its parent was opened.
@MainActor func startsBrowseClick() -> Bool {
    guard let event = NSApp.currentEvent, event.type == .leftMouseUp || event.type == .leftMouseDown else { return true }
    return event.clickCount <= 1
}

struct DirectoryTrail: Codable, Equatable {
    private(set) var tip: String?

    mutating func visit(_ path: String) {
        if let tip, PathRules.contains(tip, under: path) { return }
        tip = path
    }

    func paths(from root: String, through current: String) -> [String] {
        let end = tip.flatMap { candidate in
            PathRules.contains(candidate, under: current) && PathRules.contains(candidate, under: root) ? candidate : nil
        } ?? current
        var items = [end]
        while let path = items.last, path != root,
              let parent = PathRules.parent(of: path), PathRules.contains(parent, under: root) {
            items.append(parent)
        }
        return items.reversed()
    }
}

struct DirectoryBreadcrumb: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let root: String
    let rootName: String
    let path: String
    let trail: DirectoryTrail
    let model: IndexViewModel?
    var canBrowse = true
    var compact = false
    let open: (String) -> Void

    var body: some View {
        let items = trail.paths(from: root, through: path)
        HStack(spacing: zoom.points(5)) {
            if !compact {
                Menu {
                    ForEach(items, id: \.self) { item in
                        Button(item == root ? rootName : PathRules.name(of: item)) { open(item) }
                            .disabled(item == path)
                    }
                } label: {
                    Image(systemName: "folder")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(!canBrowse)
                .accessibilityLabel(language.text("当前路径"))
                .pathContextMenu(path, detail: model.map { .folder($0) })
            }
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: zoom.points(4)) {
                        ForEach(items, id: \.self) { item in
                            if item != items.first { Image(systemName: "chevron.right").font(zoom.caption2).foregroundStyle(.secondary) }
                            crumb(item)
                                .contentShape(Rectangle())
                                .help(item)
                                .pathContextMenu(item, detail: model.map { .folder($0) })
                                .id(item)
                        }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
                .scrollIndicators(.hidden)
                .onChange(of: items, initial: true) {
                    if let last = items.last { proxy.scrollTo(last, anchor: .trailing) }
                }
            }
        }
        .font(compact ? zoom.caption : zoom.formDetail)
        .frame(height: zoom.points(compact ? 21 : 25))
        .help(path)
    }

    @ViewBuilder private func crumb(_ item: String) -> some View {
        let label = item == root ? rootName : PathRules.name(of: item)
        if item == path {
            Text(label).fontWeight(.semibold)
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, zoom.points(6)).padding(.vertical, zoom.points(3))
                .background(Color.accentColor.opacity(0.19), in: RoundedRectangle(cornerRadius: 5))
                .accessibilityAddTraits(.isSelected)
        } else {
            let isForward = PathRules.contains(item, under: path)
            Button { open(item) } label: {
                ZStack(alignment: .leading) {
                    Text(label).fontWeight(.semibold).hidden()
                    Text(label).foregroundStyle(compact || isForward ? .secondary : .primary)
                }
                .padding(.horizontal, zoom.points(6)).padding(.vertical, zoom.points(3))
            }
            .buttonStyle(BrowseButtonStyle())
            .disabled(!canBrowse)
            .accessibilityLabel(label)
            .accessibilityHint(isForward ? language.text("最近访问的下级目录") : "")
        }
    }
}
