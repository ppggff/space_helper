import Foundation

/// The effects of removing a location and, when offered, also stopping the
/// shared monitor. A location's own data and its included disks are separate.
struct LocationRemoval: Equatable {
    struct Effect: Equatable {
        let keepsIndex: Bool
        let disksToRemove: [IncludedDisk]
        let disksToKeep: [IncludedDisk]

        var deletesData: Bool { !keepsIndex || !disksToRemove.isEmpty }
    }

    let location: MonitorLocation
    let users: [MonitorLocation]
    let includedBy: String?
    let disabled: [String]
    let standard: Effect
    let stopping: Effect?
}

extension DiskInclusion {
    func removal(of location: MonitorLocation, among all: [MonitorLocation], removing pending: Set<UUID> = []) -> LocationRemoval {
        let users = users(ofDataLeftBy: location.id, among: all)
        let standard = removalEffect(of: location, among: all, removing: pending)
        let stopping = users.isEmpty ? nil : removalEffect(of: location, among: separated(users, in: all, removing: pending), removing: pending)
        let others = all.filter { !$0.isDisk && $0.id != location.id }
        let disabled = others.filter { !$0.isEnabled && $0.storageID == location.storageID }.map(\.path)
        let parent = others.first { folder in
            guard let uuid = location.volumeUUID, location.volumeRoot == "/",
                  folder.isEnabled, folder.groupedPaths?.isEmpty != false else { return false }
            return disks(of: folder).contains { $0.volumeUUID == uuid && $0.exception == nil }
        }
        return LocationRemoval(location: location, users: users, includedBy: parent?.path, disabled: disabled,
                               standard: standard, stopping: stopping)
    }

    func removalEffect(of location: MonitorLocation, among all: [MonitorLocation], removing pending: Set<UUID>) -> LocationRemoval.Effect {
        let remaining = all.filter { $0.id != location.id }
        let shared = remaining.contains { $0.storageID == location.storageID }
            || locations(for: remaining).contains { $0.storageID == location.storageID }
        let folders = remaining.filter { !$0.isDisk }
        var remove = [IncludedDisk](), keep = [IncludedDisk]()
        for disk in disks(of: location) where disk.exception == nil {
            guard let dataset = wholeDisk(volumeUUID: disk.volumeUUID, removing: pending) else { continue }
            let used = folders.contains { other in
                other.storageID == dataset.id || disks(of: other).contains { $0.volumeUUID == disk.volumeUUID }
            }
            if used { keep.append(disk) } else { remove.append(disk) }
        }
        return .init(keepsIndex: shared, disksToRemove: remove, disksToKeep: keep)
    }
}

extension LocationRemoval {
    func title(in language: InterfaceLanguage) -> String {
        language.text("移除监控位置「\(location.displayName(in: language))」？")
    }

    func button(in language: InterfaceLanguage) -> String {
        if stopping != nil { return language.text("移除位置，继续监控") }
        if !standard.deletesData { return language.text("仅移除位置") }
        return language.text("移除并删除索引和历史")
    }

    func message(in language: InterfaceLanguage) -> String {
        func names(_ paths: [String]) -> String {
            paths.map { language.text("「\($0)」") }.joined(separator: language.text("、"))
        }
        // If both choices concern just the shared folder named above them,
        // don't repeat its full path in every paragraph.
        let singleFolder = !users.isEmpty && users.allSatisfy { $0.storageID == location.storageID }
            && standard.disksToKeep.isEmpty && standard.disksToRemove.isEmpty
        func explanation(_ effect: Effect) -> String {
            if singleFolder {
                return effect.keepsIndex ? language.text("将保留索引和变化历史。")
                    : language.text("将永久删除本地索引和变化历史。")
            }
            var keep = effect.disksToKeep.map(\.name)
            var remove = effect.disksToRemove.map(\.name)
            if effect.keepsIndex { keep.insert(location.dataPath, at: 0) }
            else { remove.insert(location.dataPath, at: 0) }
            var lines = [String]()
            if !keep.isEmpty { lines.append(language.text("将保留\(names(keep))的索引和变化历史。")) }
            if !remove.isEmpty { lines.append(language.text("将永久删除\(names(remove))的本地索引和变化历史。")) }
            return lines.joined(separator: "\n")
        }

        var parts = [String]()
        if location.path != location.dataPath { parts.append(language.text("「\(location.path)」使用上级目录的索引。")) }
        if let stopping {
            let folders = names(Set(users.map(\.dataPath)).sorted())
            parts.append(language.text("\(names(users.map(\.path)))正在使用\(folders)的数据。"))
            let scope = singleFolder ? language.text("监控范围仍包括整个目录。") : language.text("仍会完整监控\(folders)。")
            parts.append([names([button(in: language)]), explanation(standard), scope].joined(separator: "\n"))
            parts.append([names([language.text("移除并停止监控")]), explanation(stopping),
                          language.text("共用数据的位置会改用其他索引，必要时重新扫描。")].joined(separator: "\n"))
        } else {
            parts.append(explanation(standard))
        }
        if standard.keepsIndex, let includedBy {
            parts.append(language.text("这块磁盘仍在「\(includedBy)」的监控范围内。"))
        } else if !disabled.isEmpty {
            parts.append(language.text("已停用的\(names(disabled))仍需使用这份数据。"))
        }
        parts.append(language.text("磁盘上的文件不受影响。"))
        return parts.joined(separator: "\n\n")
    }
}
