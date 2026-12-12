import SwiftUI
import UIKit

/// 应用内可切换的桌面图标定义。
/// 对应 `App/Assets.xcassets/` 下的各个 `.appiconset`（主图标为 `AppIcon`，备用图标通过 `ASSETCATALOG_COMPILER_INCLUDE_ALL_APPICON_ASSETS` 自动编译）。
enum AppIconOption: String, CaseIterable, Identifiable, Hashable {
    case `default`
    case bookmark
    case teal
    case mint
    case sakura
    case darkRose
    case classic

    enum Group: String, CaseIterable {
        case teal
        case pink
        case classic

        var title: String {
            switch self {
            case .teal: return "青绿系列"
            case .pink: return "粉色系列"
            case .classic: return "怀旧"
            }
        }
    }

    var id: String { rawValue }

    /// 传给 `UIApplication.shared.setAlternateIconName(_:)` 的名称，`nil` 表示恢复默认主图标
    var alternateIconName: String? {
        switch self {
        case .default: return nil
        case .bookmark: return "AppIconBookmark"
        case .teal: return "AppIconTeal"
        case .mint: return "AppIconMint"
        case .sakura: return "AppIconSakura"
        case .darkRose: return "AppIconDarkRose"
        case .classic: return "AppIconClassic"
        }
    }

    /// `Assets.xcassets/IconPreviews/` 下对应的预览图资源名
    var previewAssetName: String {
        switch self {
        case .default: return "AppIconPreviewDefault"
        case .bookmark: return "AppIconPreviewBookmark"
        case .teal: return "AppIconPreviewTeal"
        case .mint: return "AppIconPreviewMint"
        case .sakura: return "AppIconPreviewSakura"
        case .darkRose: return "AppIconPreviewDarkRose"
        case .classic: return "AppIconPreviewClassic"
        }
    }

    var title: String {
        switch self {
        case .default: return "默认"
        case .bookmark: return "青绿书签"
        case .teal: return "经典青绿"
        case .mint: return "薄荷叠层"
        case .sakura: return "樱花粉"
        case .darkRose: return "暗夜樱粉"
        case .classic: return "经典 Eh"
        }
    }

    var subtitle: String {
        switch self {
        case .default: return "柔圆青绿 · 液态玻璃"
        case .bookmark: return "项目标志 · 液态玻璃"
        case .teal: return "叠层书脊 · 液态玻璃"
        case .mint: return "双色青绿 · 液态玻璃"
        case .sakura: return "樱花玫瑰 · 液态玻璃"
        case .darkRose: return "曜石发光 · 液态玻璃"
        case .classic: return "源自 Android 版经典图标"
        }
    }

    var group: Group {
        switch self {
        case .default, .bookmark, .teal, .mint: return .teal
        case .sakura, .darkRose: return .pink
        case .classic: return .classic
        }
    }

    static func options(in group: Group) -> [AppIconOption] {
        allCases.filter { $0.group == group }
    }

    static func from(alternateIconName: String?) -> AppIconOption {
        guard let alternateIconName else { return .default }
        return allCases.first { $0.alternateIconName == alternateIconName } ?? .default
    }
}

/// 统一管理当前应用图标状态，确保“外观与列表”、“应用图标”与“关于”页实时同步。
@MainActor @Observable
final class AppIconManager {
    static let shared = AppIconManager()

    private(set) var current: AppIconOption
    private(set) var updatingOption: AppIconOption?

    var isUpdating: Bool { updatingOption != nil }

    private init() {
        current = AppIconOption.from(alternateIconName: UIApplication.shared.alternateIconName)
    }

    func sync() {
        current = AppIconOption.from(alternateIconName: UIApplication.shared.alternateIconName)
    }

    func select(_ option: AppIconOption) async throws {
        guard option != current, !isUpdating else { return }
        guard UIApplication.shared.supportsAlternateIcons else { return }
        updatingOption = option
        defer { updatingOption = nil }
        try await UIApplication.shared.setAlternateIconName(option.alternateIconName)
        sync()
    }
}

/// 带 iOS 连续圆角与应用内细描边的图标缩略图
struct AppIconThumbnail: View {
    let option: AppIconOption
    var size: CGFloat = 56
    var shadow: Bool = false

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
    }

    var body: some View {
        Image(option.previewAssetName)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .clipShape(shape)
            .overlay(shape.strokeBorder(.primary.opacity(0.12), lineWidth: 0.5))
            .shadow(color: shadow ? .black.opacity(0.14) : .clear, radius: shadow ? 6 : 0, y: shadow ? 2 : 0)
            .accessibilityHidden(true)
    }
}

/// 应用图标选择器。由“我的” › 外观与列表 › 应用图标 进入
struct AppIconPickerView: View {
    @Environment(AppModel.self) private var model
    private let manager = AppIconManager.shared

    var body: some View {
        Form {
            Section(AppIconOption.Group.teal.title) {
                ForEach(AppIconOption.options(in: .teal)) { option in
                    iconRow(option)
                }
            }

            Section(AppIconOption.Group.pink.title) {
                ForEach(AppIconOption.options(in: .pink)) { option in
                    iconRow(option)
                }
            }

            Section {
                ForEach(AppIconOption.options(in: .classic)) { option in
                    iconRow(option)
                }
            } header: {
                Text(AppIconOption.Group.classic.title)
            } footer: {
                Text("所有图标均已适配 iOS 深色与色调主屏幕样式。更换时系统会弹出确认提示。")
            }
        }
        .navigationTitle("应用图标")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { manager.sync() }
    }

    private func iconRow(_ option: AppIconOption) -> some View {
        let isSelected = manager.current == option
        let isUpdatingThis = manager.updatingOption == option

        return Button {
            Task {
                do {
                    try await manager.select(option)
                } catch {
                    model.toast.error(error)
                }
            }
        } label: {
            HStack(spacing: 14) {
                AppIconThumbnail(option: option, size: 56, shadow: true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(option.title)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                    Text(option.subtitle)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                if isUpdatingThis {
                    ProgressView()
                } else if isSelected {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(manager.isUpdating)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityHint(isSelected ? "当前正在使用" : "轻点切换为该应用图标")
    }
}
