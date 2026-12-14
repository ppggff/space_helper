import SwiftUI

enum FileListLayout {
    static let containerInset: CGFloat = 12
    static let cellInset: CGFloat = 10
    static let columnSpacing: CGFloat = 6
    static let iconWidth: CGFloat = 16
    static let searchLocationWidth: CGFloat = 52
}

struct FileListTable<Columns: View, Rows: View>: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.displayScale) private var displayScale
    let title: String
    var titleAction: (() -> Void)? = nil
    @ViewBuilder var columns: Columns
    @ViewBuilder var rows: Rows

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8)
        VStack(spacing: 0) {
            HStack(spacing: zoom.points(FileListLayout.columnSpacing)) {
                Group {
                    if let titleAction {
                        Button(action: titleAction) {
                            Text(title).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityIdentifier("issue-sort-path")
                    } else {
                        Text(title).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }.padding(.leading, zoom.points(FileListLayout.iconWidth + FileListLayout.columnSpacing))
                columns
            }
            .font(zoom.formDetail)
            .foregroundStyle(.secondary)
            .padding(.horizontal, zoom.points(FileListLayout.cellInset))
            .frame(height: zoom.points(26))
            .background(.primary.opacity(0.06))
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) { rows }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(.primary.opacity(0.14), lineWidth: 1 / displayScale)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

struct FileListSectionHeading: View {
    @Environment(\.interfaceScale) private var zoom
    let title: String
    var count: String? = nil

    var body: some View {
        HStack {
            Text(title).font(zoom.formBody.weight(.semibold))
            Spacer(minLength: zoom.points(6))
            if let count { Text(count).font(zoom.formDetail).foregroundStyle(.secondary) }
        }
    }
}

struct FileListRow<Columns: View>: View {
    @Environment(\.interfaceScale) private var zoom
    let name: String
    var detail: String? = nil
    var symbol = "doc"
    @ViewBuilder var columns: Columns

    var body: some View {
        HStack(spacing: zoom.points(FileListLayout.columnSpacing)) {
            Image(systemName: symbol)
                .font(zoom.formDetail)
                .foregroundStyle(.secondary)
                .frame(width: zoom.points(FileListLayout.iconWidth))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: zoom.points(2)) {
                Text(name).font(zoom.formDetail.weight(.medium))
                if let detail, !detail.isEmpty {
                    Text(detail).font(zoom.formDetail).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
            columns.font(zoom.formDetail)
        }
        .padding(.horizontal, zoom.points(FileListLayout.cellInset))
        .padding(.vertical, zoom.points(4))
        .frame(minHeight: zoom.points(27))
        .background(alignment: .bottom) { Divider().padding(.horizontal, zoom.points(FileListLayout.cellInset)) }
        .contentShape(Rectangle())
    }
}

struct FileListCell: View {
    @Environment(\.interfaceScale) private var zoom
    let value: String
    let width: CGFloat
    var tint: Color = .primary

    var body: some View {
        Text(value)
            .lineLimit(1)
            .truncationMode(.middle)
            .monospacedDigit()
            .foregroundStyle(tint)
            .frame(width: zoom.points(width), alignment: .trailing)
    }
}
