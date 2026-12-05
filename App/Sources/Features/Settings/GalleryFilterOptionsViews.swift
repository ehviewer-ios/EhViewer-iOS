import SwiftUI
import EhCore
import EhStorage

/// 默认分类（高级搜索“恢复默认”时勾选的分类）。对应 Android `default_categories`
struct DefaultCategoriesView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let mask = model.binding(\.defaultCategories)
        List {
            Section {
                ForEach(EhCategory.ordered, id: \.rawValue) { cat in
                    let on = mask.wrappedValue & cat.rawValue != 0
                    Button {
                        let next = mask.wrappedValue ^ cat.rawValue
                        guard next != 0 else {
                            Haptics.light()
                            model.toast.show("至少保留一个分类", systemImage: "info.circle")
                            return
                        }
                        mask.wrappedValue = next
                    } label: {
                        HStack {
                            CategoryBadge(category: cat)
                            Spacer()
                            if on {
                                Image(systemName: "checkmark")
                                    .fontWeight(.semibold)
                                    .foregroundStyle(.tint)
                                    .accessibilityHidden(true)
                            }
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            } footer: {
                Text("高级搜索点击“恢复默认”时会勾选这些分类，至少保留一项。")
            }
        }
        .navigationTitle("默认分类")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("全选") {
                    mask.wrappedValue = EhCategory.all.rawValue
                }
                .disabled(mask.wrappedValue == EhCategory.all.rawValue)
            }
        }
    }
}
