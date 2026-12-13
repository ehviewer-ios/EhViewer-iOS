import SwiftUI

/// “更多”菜单图标：iOS 26 起导航栏按钮自带圆形玻璃背景，使用不带圆圈的 ellipsis 避免双圆圈
enum MoreMenuIcon {
    static var systemName: String {
        if #available(iOS 26, *) { return "ellipsis" }
        return "ellipsis.circle"
    }
}

/// 统一的筛选图标：iOS 26 起去掉外圈避免双圆圈
enum FilterMenuIcon {
    static func systemName(active: Bool) -> String {
        if #available(iOS 26, *) { return "line.3.horizontal.decrease" }
        return active ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle"
    }
}

/// 非提交型 Sheet 的统一关闭按钮（iOS 26 使用系统 `.close` 角色，iOS 17–25 显示「完成」）
struct SheetCloseButton: View {
    let action: () -> Void

    var body: some View {
        if #available(iOS 26, *) {
            Button(role: .close, action: action)
        } else {
            Button("完成", action: action)
        }
    }
}

/// 列表顶部紧凑可交互筛选芯片：点文字可修改该筛选，点右侧 `×` 单独清除
struct FilterChip: View {
    let title: String
    var systemImage: String?
    var onTap: (() -> Void)?
    var onClear: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            if let onTap {
                Button(action: onTap) {
                    chipLabel
                }
                .buttonStyle(.plain)
            } else {
                chipLabel
            }
            Button(action: onClear) {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 28, minHeight: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("清除\(title)"))
        }
        .padding(.leading, 10)
        .padding(.trailing, 2)
        .frame(minHeight: 32)
        .background(Color.accentColor.opacity(0.12), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.25), lineWidth: 0.5))
    }

    private var chipLabel: some View {
        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
            Text(title)
                .font(.caption.weight(.medium))
                .lineLimit(1)
        }
        .foregroundStyle(Color.accentColor)
        .frame(minHeight: 28)
        .contentShape(Rectangle())
    }
}

extension EnvironmentValues {
    /// 导航栏下方已显示结果数，列表内的同一计数可以隐藏。
    @Entry var isSearchCountPinned = false
}

/// 轻量列表结果摘要行（无厚重灰底卡片，避免与顶部搜索栏视觉重复）
struct ResultSummaryBar: View {
    let text: String?
    var resetTitle: String?
    var onReset: (() -> Void)?
    @Environment(\.isSearchCountPinned) private var isCountPinned

    /// 站点未给出总数时，分页列表只能报告已加载的条数。
    static func onlineCount(_ count: String?, loaded: Int) -> String? {
        if let count, !count.isEmpty { return "约 \(count) 个结果" }
        return loaded > 0 ? "已加载 \(loaded) 项" : nil
    }

    var body: some View {
        HStack(spacing: 8) {
            if let text, !text.isEmpty {
                Text(text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    // 保留行高，避免慢速滚动时列表跳动；重置按钮仍可用。
                    .opacity(isCountPinned ? 0 : 1)
                    .animation(isCountPinned ? nil : .easeIn(duration: 0.16), value: isCountPinned)
            }
            Spacer(minLength: 8)
            if let resetTitle, let onReset {
                Button(action: onReset) {
                    Text(resetTitle)
                        .font(.caption.weight(.semibold))
                        .frame(minHeight: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
            }
        }
    }
}

/// 为数字键盘等无回车键输入场景提供标准顶部“完成”收起按钮
extension View {
    func keyboardDoneButton(_ action: @escaping () -> Void) -> some View {
        toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成", action: action)
                    .fontWeight(.semibold)
            }
        }
    }

    /// iPad 横屏/宽屏列表可读宽度限制（防止单行横向拉成 1000pt+ 导致封面与元信息跨屏分离）
    func readableListWidth() -> some View {
        modifier(ReadableListWidthModifier())
    }
}

private struct ReadableListWidthModifier: ViewModifier {
    @Environment(\.horizontalSizeClass) private var sizeClass

    func body(content: Content) -> some View {
        if sizeClass == .regular {
            content
                .frame(maxWidth: 820)
                .frame(maxWidth: .infinity)
        } else {
            content
        }
    }
}
