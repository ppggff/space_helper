import SpaceHelperCore
import SwiftUI

/// Only disks that the location is about to stop including. Excluding by
/// volume UUID never changes skipped paths or requests deletion of a dataset.
struct DiskExclusion: Equatable {
    enum Monitoring: Equatable { case separate, shared, none }

    struct Change: Equatable {
        let disk: IncludedDisk
        let monitoring: Monitoring
    }

    let location: MonitorLocation
    let options: LocationDiskOptions
    let changes: [Change]

    func title(in language: InterfaceLanguage) -> String {
        if changes.count == 1 { return language.text("从「\(location.path)」排除磁盘「\(changes[0].disk.name)」？") }
        return language.text("从「\(location.path)」排除这些磁盘？")
    }

    func action(in language: InterfaceLanguage) -> String {
        language.text("从此位置排除")
    }

    func message(in language: InterfaceLanguage) -> String {
        let retention = changes.count == 1
            ? language.text("「\(location.path)」和「\(changes[0].disk.name)」已有的索引和变化历史都会保留。")
            : language.text("「\(location.path)」和下列磁盘已有的索引和变化历史都会保留。")
        let scope = language.text("此位置不再统计被排除磁盘上的文件，磁盘容量仍会显示。")
        var parts = [retention, scope]
        for state in [Monitoring.separate, .shared, .none] {
            let disks = changes.filter { $0.monitoring == state }
            guard !disks.isEmpty else { continue }
            let names = disks.map { language.text("「\($0.disk.path)」") }.joined(separator: language.text("、"))
            switch state {
            case .separate: parts.append(language.text("\(names)的独立监控不受影响。"))
            case .shared: parts.append(language.text("\(names)仍在其他位置的监控范围内。"))
            case .none: parts.append(language.text("\(names)将停止整盘文件监控。重新启用时可沿用已有数据。"))
            }
        }
        return parts.joined(separator: "\n\n")
    }

    /// Skipping a mount point changes the surrounding folder's path rules.
    /// A path *inside* the disk can change its own scope.
    static func skippedPathNotice(_ path: String, adding: Bool, disks: [IncludedDisk], in language: InterfaceLanguage) -> String? {
        let covered = disks.filter { $0.exception != .copy && PathRules.contains($0.path, under: path) }
        guard !covered.isEmpty else { return nil }
        let names = covered.map { language.text("「\($0.path)」") }.joined(separator: language.text("、"))
        var message = language.text("将保留\(names)的索引和变化历史。")
        if adding && covered.contains(where: { $0.exception == nil }) {
            message += "\n" + language.text("如果只想排除整块磁盘，请取消并在「其他磁盘」中关闭对应开关。这样也会保留此位置的变化历史。")
        }
        return message
    }
}

extension DiskInclusion {
    func exclusion(for location: MonitorLocation, options: LocationDiskOptions,
                   among all: [MonitorLocation], removing pending: Set<UUID> = []) -> DiskExclusion? {
        var proposed = location
        options.apply(to: &proposed)
        let kept = Set(disks(of: proposed, sharing: all).filter { $0.exception == nil }.map(\.id))
        let excluded = disks(of: location, sharing: all).filter { $0.exception == nil && !kept.contains($0.id) }
        guard !excluded.isEmpty else { return nil }
        // A second enclosing location or a child sharing a whole-disk index
        // can keep the monitor even when there is no explicit disk location.
        var changed = all
        guard let index = changed.firstIndex(where: { $0.id == location.id }) else { return nil }
        options.apply(to: &changed[index])
        let remaining = locations(for: changed, removing: pending)
        let changes = excluded.map { disk -> DiskExclusion.Change in
            if changed.contains(where: { $0.isEnabled && $0.isWholeDisk(disk.volumeUUID) }) {
                return .init(disk: disk, monitoring: .separate)
            }
            let shared = remaining.contains { $0.isWholeDisk(disk.volumeUUID) }
            return .init(disk: disk, monitoring: shared ? .shared : .none)
        }
        return DiskExclusion(location: location, options: options, changes: changes)
    }
}

extension View {
    func diskExclusionDialog(_ pending: Binding<DiskExclusion?>, language: InterfaceLanguage,
                             confirm: @escaping (DiskExclusion) -> Void) -> some View {
        confirmationDialog(pending.wrappedValue?.title(in: language) ?? "", isPresented: Binding(
            get: { pending.wrappedValue != nil },
            set: { if !$0 { pending.wrappedValue = nil } }
        ), titleVisibility: .visible, presenting: pending.wrappedValue) { change in
            Button(change.action(in: language)) { confirm(change) }
        } message: { change in
            Text(verbatim: change.message(in: language))
        }
    }
}
