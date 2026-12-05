import SwiftUI

/// 多选模式下网格单元右上角的勾选标记（收藏 / 下载共用）
struct SelectionCheckmark: View {
    let selected: Bool

    var body: some View {
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .font(.title3)
            .symbolRenderingMode(.palette)
            .foregroundStyle(Color.white, selected ? Color.accentColor : Color.black.opacity(0.35))
            .shadow(radius: 1)
            .accessibilityHidden(true) // 选中状态由单元的 .isSelected trait 播报
    }
}

/// 按日期跳转（新版分页 seek）
struct FavoritesDateJumpSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var date = Date()
    let favOrder: String?
    let onJump: (Date) -> Void
    let onJumpLatest: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button {
                        onJumpLatest()
                        dismiss()
                    } label: {
                        Label("回到最新", systemImage: "arrow.uturn.left")
                    }
                }
                Section {
                    DatePicker("日期", selection: $date, in: ...Date(), displayedComponents: .date)
                        .datePickerStyle(.graphical)
                } footer: {
                    Text(favOrder == "p" ? "按发布时间跳转到所选日期附近。" : "按收藏时间跳转到所选日期附近。")
                }
            }
            .navigationTitle("跳转到日期")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("跳转") {
                        onJump(date)
                        dismiss()
                    }
                }
            }
        }
    }
}
