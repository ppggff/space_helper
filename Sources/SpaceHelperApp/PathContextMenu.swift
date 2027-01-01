import AppKit
import SpaceHelperCore
import SwiftUI

enum PathSpaceDetail {
    case file(FileMetadata)
    case folder(IndexViewModel)

    init?(record: FileMetadata, model: IndexViewModel) {
        switch record.kind {
        case .file: self = .file(record)
        case .directory: self = .folder(model)
        case .symlink, .other: return nil
        }
    }

    var title: String.LocalizationValue {
        switch self {
        case .file: "文件空间详情"
        case .folder: "文件夹空间详情"
        }
    }
}

extension View {
    func pathContextMenu(_ path: String?, detail: PathSpaceDetail? = nil, canReveal: Bool = true) -> some View {
        modifier(PathContextMenu(path: path, detail: detail, canReveal: canReveal))
    }

    func pathContextMenu(for record: FileMetadata?, model: IndexViewModel, showFiles: ((String) -> Void)? = nil) -> some View {
        modifier(PathContextMenu(path: record?.path, detail: record.flatMap { PathSpaceDetail(record: $0, model: model) },
                                 canReveal: true, showFiles: showFiles))
    }
}

private struct PathContextMenu: ViewModifier {
    @Environment(\.interfaceLanguage) private var language
    @State private var presentedDetail: PresentedDetail?
    let path: String?
    let detail: PathSpaceDetail?
    let canReveal: Bool
    var showFiles: ((String) -> Void)? = nil

    private struct PresentedDetail: Identifiable {
        let path: String
        let detail: PathSpaceDetail
        var id: String { path }
    }

    func body(content: Content) -> some View {
        if let path {
            content
                .contextMenu {
                    if let showFiles {
                        Button(language.text("查看文件列表")) { showFiles(path) }
                        Divider()
                    }
                    Button(language.text("在 Finder 中显示")) {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                    }
                    .disabled(!canReveal)

                    Button(language.text("复制完整路径")) {
                        let pasteboard = NSPasteboard.general
                        pasteboard.clearContents()
                        pasteboard.setString(path, forType: .string)
                    }

                    if let detail {
                        Divider()
                        Button(language.text(detail.title)) {
                            presentedDetail = PresentedDetail(path: path, detail: detail)
                        }
                    }
                }
                .popover(item: $presentedDetail) { item in
                    switch item.detail {
                    case .file(let record): FileSpaceDetailView(record: record).scaleAppSheet()
                    case .folder(let model): FolderSpaceDetailView(path: item.path, model: model).scaleAppSheet()
                    }
                }
        } else {
            content
        }
    }
}

private struct FolderSpaceDetailView: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    @State private var totals: DirectoryTotals?
    @State private var isReading = true
    let path: String
    let model: IndexViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: zoom.points(8)) {
            Text(PathRules.name(of: path)).font(zoom.formTitle)
            if isReading {
                ProgressView().controlSize(zoom.smallControl)
                    .accessibilityLabel(language.text("正在读取文件夹空间详情"))
            } else if let totals {
                let estimate = language.text("去重估算 \(language.bytes(totals.uniqueAllocatedSize))")
                let byPath = language.text("按路径分配 \(language.bytes(totals.allocatedSize))")
                Text(model.allocationMeasure == .estimated ? estimate : byPath)
                Text(model.allocationMeasure == .estimated ? byPath : estimate)
                Text(language.text("预计可释放 \(language.bytes(totals.freeableSize))"))
                Text(language.text("根据已索引文件估算")).font(zoom.formDetail).foregroundStyle(.secondary)
            } else {
                Text(language.text("索引中没有此文件夹的空间统计")).font(zoom.formDetail).foregroundStyle(.secondary)
            }
        }
        .padding().frame(minWidth: zoom.points(235), alignment: .leading)
        .task(id: path) {
            isReading = true
            let current = await model.indexedDirectoryTotals(at: path)
            guard !Task.isCancelled else { return }
            totals = current
            isReading = false
        }
    }
}
