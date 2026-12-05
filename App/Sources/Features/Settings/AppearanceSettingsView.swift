import SwiftUI
import UIKit
import EhStorage

/// 外观：主题、应用图标、列表样式、缩略图、详情页显示项。由“我的” › 外观 进入（拆分自 Android `EhFragment`）
struct AppearanceSettingsView: View {
    @Environment(AppModel.self) private var model
    private let iconManager = AppIconManager.shared

    var body: some View {
        Form {
            Section {
                Picker("主题", selection: model.themeBinding) {
                    ForEach(AppTheme.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                if UIApplication.shared.supportsAlternateIcons {
                    NavigationLink {
                        AppIconPickerView()
                    } label: {
                        HStack(spacing: 10) {
                            Text("应用图标")
                            Spacer()
                            Text(iconManager.current.title)
                                .foregroundStyle(.secondary)
                            AppIconThumbnail(option: iconManager.current, size: 28)
                        }
                    }
                }
            }

            Section {
                SettingsPicker("列表模式", selection: model.binding(\.listMode),
                               options: EhSettings.ListMode.allCases) { $0.title }
                SettingsPicker("列表封面尺寸", selection: model.binding(\.detailSize),
                               options: EhSettings.DetailSize.allCases) { $0.title }
                SettingsPicker("缩略图尺寸", selection: model.binding(\.thumbSize),
                               options: EhSettings.ThumbSize.allCases) { $0.title }
                Toggle("显示页数", isOn: model.binding(\.showGalleryPages))
                Toggle("显示日文标题", isOn: model.binding(\.showJpnTitle))
            } header: {
                Text("画廊列表")
            } footer: {
                Text("“列表封面尺寸”用于列表模式，“缩略图尺寸”用于网格模式。显示页数需要额外的网络请求，列表加载会稍慢。")
            }

            Section {
                SettingsPicker("缩略图分辨率", selection: model.binding(\.thumbResolution),
                               options: EhSettings.ThumbResolution.allCases) { $0.title }
                Toggle("使用备用缩略图地址", isOn: model.binding(\.fixThumbUrl))
            } header: {
                Text("缩略图")
            } footer: {
                Text("缩略图分辨率越高画面越清晰，但消耗流量更多；备用缩略图地址在部分网络下加载更快。")
            }

            Section("画廊详情") {
                Toggle("显示阅读进度", isOn: model.binding(\.showReadProgress))
                Toggle("显示评论", isOn: model.binding(\.showGalleryComment))
                Toggle("显示评分", isOn: model.binding(\.showGalleryRating))
            }
        }
        .navigationTitle("外观")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { iconManager.sync() }
    }
}
