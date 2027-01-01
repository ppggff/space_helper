import Combine
import SwiftUI
import SpaceHelperCore

/// A disk as the panels show it. The one that holds the open folder has no `included`.
@MainActor
struct DiskReading: Identifiable {
    let name: String
    let path: String
    let volumeUUID: String
    let history: VolumeHistoryModel
    let included: IncludedDisk?
    /// Monitors the disk or, for the one that holds the folder, the location on it.
    /// Nil if only the capacity is recorded.
    let model: IndexViewModel?

    nonisolated var id: String { volumeUUID + path }
    var ownDiskAway = false
    var isAway: Bool { included.map { !$0.isMounted } ?? ownDiskAway }
    var historyKey: String { id + (isAway ? ":away:" : ":live:") + String(describing: ObjectIdentifier(history)) }
    private var space: (available: Int64, capacity: Int64)? {
        guard let sample = history.reports[.hour]?.latest,
              let capacity = sample.capacity, capacity > 0 else { return nil }
        return (sample.available, capacity)
    }

    var availableShare: Double? {
        isAway ? nil : space.map { Double($0.available) / Double($0.capacity) }
    }

    func shortReading(in language: InterfaceLanguage) -> String {
        if isAway { return language.text("未连接") }
        return space.map { language.bytes($0.available) } ?? "—"
    }

    func reading(in language: InterfaceLanguage) -> String {
        if isAway { return language.text("未连接") }
        guard let space else { return "—" }
        let used = UIFormat.percent(1 - Double(space.available) / Double(space.capacity))
        return language.text("可用 \(language.bytes(space.available))") + " · " + language.text("已用 \(used)")
    }

    /// Nil for the disk that holds the folder.
    func status(in language: InterfaceLanguage) -> String? {
        guard let included else { return nil }
        guard included.state == .monitored else { return language.text(included.stateText) }
        guard let model else { return language.text("已停止") }
        return language.text(model.isMonitoring && !model.isStarting ? included.stateText : model.statusMessage)
    }

    /// Capacity-only volumes have no directory totals. Keep the capacity and
    /// the reason visible without treating either as the folder's size.
    func listingNote(in language: InterfaceLanguage) -> String? {
        guard let status = status(in: language) else { return nil }
        if case .capacityOnly = included?.state { return status + " · " + reading(in: language) }
        return status == language.text("监控中") ? nil : status
    }

    static func second(of disks: [DiskReading], choice: SecondDisk) -> DiskReading? {
        switch choice {
        case .hidden: nil
        case .volume(let uuid): disks.first { $0.volumeUUID == uuid }
        case .automatic: disks.min { ($0.availableShare ?? 2) < ($1.availableShare ?? 2) }
        }
    }
}

/// Changes when other models have to calculate a change, or another range.
struct DiskSummaryKey: Equatable {
    let models: [ObjectIdentifier]
    let shown: ObjectIdentifier
    let interval: ChangeInterval
    let byPath: Bool
    let merged: Bool

    @MainActor init(disks: [DiskReading], model: IndexViewModel) {
        models = disks.compactMap { $0.model.map(ObjectIdentifier.init) }
        shown = ObjectIdentifier(model)
        interval = model.changeInterval
        byPath = model.changesByPath
        merged = model.includesOtherDisks
    }
}

/// Follows the capacity of several disks.
struct SecondDiskReading<Content: View>: View {
    let others: [DiskReading]
    let choice: SecondDisk
    @ViewBuilder let content: (DiskReading?) -> Content
    @State private var revision = 0

    var body: some View {
        let _ = revision
        content(DiskReading.second(of: others, choice: choice)).modifier(DiskUpdates(disks: others, revision: $revision))
    }
}

struct DiskUpdates: ViewModifier {
    let disks: [DiskReading]
    @Binding var revision: Int

    func body(content: Content) -> some View {
        content.onReceive(Publishers.MergeMany(disks.map { $0.history.objectWillChange }).receive(on: RunLoop.main)) { _ in
            revision &+= 1
        }
    }
}

/// All disks of the open folder, and which one the box shows beside its own.
struct DiskList: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let own: DiskReading
    let others: [DiskReading]
    let model: IndexViewModel
    let showInPanels: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var revision = 0

    var body: some View {
        let _ = revision
        VStack(alignment: .leading, spacing: zoom.points(8)) {
            row(own, note: language.text("当前目录所在的磁盘"))
            ForEach(others) { disk in
                row(disk, note: disk.status(in: language))
            }
            if !others.isEmpty {
                Divider()
                Picker(language.text("同时显示"), selection: Binding(get: { model.secondDisk }, set: { model.secondDisk = $0 })) {
                    Text(language.text("自动（可用比例最低的）")).tag(SecondDisk.automatic)
                    Text(language.text("不显示")).tag(SecondDisk.hidden)
                    ForEach(others) { Text(verbatim: $0.name).tag(SecondDisk.volume($0.volumeUUID)) }
                    // The chosen disk can belong to another folder of the location.
                    if case .volume(let uuid) = model.secondDisk, !others.contains(where: { $0.volumeUUID == uuid }) {
                        Text(language.text("不在当前目录下")).tag(model.secondDisk)
                    }
                }
                .accessibilityIdentifier("second-disk")
            }
            Divider()
            Button(language.text("在面板中查看")) {
                dismiss()
                showInPanels()
            }
            .accessibilityIdentifier("show-disks-in-panels")
        }
        .padding(zoom.points(10))
        .frame(width: zoom.points(300))
        .scalePanelPopover(zoom)
        .modifier(DiskUpdates(disks: [own] + others, revision: $revision))
    }

    private func row(_ disk: DiskReading, note: String?) -> some View {
        VStack(alignment: .leading, spacing: zoom.points(2)) {
            HStack(spacing: zoom.points(8)) {
                Text(verbatim: disk.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Text(verbatim: disk.reading(in: language)).monospacedDigit().fixedSize()
            }
            if let note, !disk.isAway { Text(verbatim: note).font(zoom.caption2).foregroundStyle(.secondary) }
        }
        .help(disk.path)
        .accessibilityElement(children: .combine)
    }
}
