import SwiftUI
import EhStorage

/// 阅读设置面板。对应 Android `GalleryMenuHelper`（dialog_gallery_menu），改动立即生效并写入设置
struct ReaderSettingsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                // 亮度放在顶部：半屏打开阅读设置时可直接边滑边预览画面亮度
                ReadingLightnessSection()

                Section {
                    Picker("阅读方向", selection: model.binding(\.readingDirection)) {
                        ForEach(EhSettings.ReadingDirection.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Picker("缩放方式", selection: model.binding(\.pageScaling)) {
                        ForEach(EhSettings.PageScaling.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .disabled(model.setting(\.readingDirection) == .topToBottom)
                    Picker("起始位置", selection: model.binding(\.startPosition)) {
                        ForEach(EhSettings.StartPosition.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .disabled(model.setting(\.readingDirection) == .topToBottom)
                    // iPad 多任务下无法锁定方向，不提供此项
                    if UIDevice.current.userInterfaceIdiom == .phone {
                        Picker("屏幕方向", selection: model.binding(\.screenRotation,
                                                                   get: { $0 == .sensor ? .default : $0 },
                                                                   set: { $0 })) {
                            ForEach(EhSettings.ScreenRotation.iosOptions, id: \.self) { Text($0.title).tag($0) }
                        }
                    }
                    Stepper(value: autoIntervalBinding, in: 1...15) {
                        LabeledContent("自动翻页间隔", value: "\(max(model.setting(\.startTransferTime), 1)) 秒")
                    }
                    if UIDevice.current.userInterfaceIdiom == .pad {
                        Toggle("横屏双页阅读", isOn: model.binding(\.landscapeSpreads))
                            .disabled(model.setting(\.readingDirection) == .topToBottom)
                    }
                    Toggle("显示页间距", isOn: model.binding(\.showPageInterval))
                } header: {
                    Text("阅读")
                } footer: {
                    Text(tapZoneDescription)
                }

                Section("显示") {
                    Toggle("全屏阅读", isOn: model.binding(\.readingFullscreen))
                    Toggle("保持屏幕常亮", isOn: model.binding(\.keepScreenOn))
                    Toggle("显示时间", isOn: model.binding(\.showClock))
                    Toggle("显示进度", isOn: model.binding(\.showProgress))
                    Toggle("显示电量", isOn: model.binding(\.showBattery))
                }

                Section {
                    Toggle("音量键翻页", isOn: model.binding(\.volumePage))
                    if model.setting(\.volumePage) {
                        Toggle("反转音量键", isOn: model.binding(\.reverseVolumePage))
                    }
                } header: {
                    Text("按键")
                } footer: {
                    Text("""
                    默认音量增为上一页、音量减为下一页（开启“反转音量键”后对调）。\
                    由于 iOS 不提供音量键事件，此功能通过监听系统音量实现：阅读时按音量键不会调节系统音量，\
                    音量处于极值时会微调一格（退出后恢复），且可能与其他正在播放的音频互相影响。
                    """)
                }
            }
            .navigationTitle("阅读设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    SheetCloseButton { dismiss() }
                }
            }
        }
    }

    private var tapZoneDescription: String {
        switch model.setting(\.readingDirection) {
        case .topToBottom:
            return "条漫模式：轻点上部向上滚一屏，轻点下部向下滚一屏，轻点中间切换工具栏；双击任意处缩放，页面放大时轻点只切换工具栏。"
        case .rightToLeft:
            return "轻点左侧下一页、右侧上一页，轻点中间切换工具栏；双击任意处缩放，页面放大时轻点只切换工具栏。"
        case .leftToRight:
            return "轻点左侧上一页、右侧下一页，轻点中间切换工具栏；双击任意处缩放，页面放大时轻点只切换工具栏。"
        }
    }

    private var autoIntervalBinding: Binding<Int> {
        let b = model.binding(\.startTransferTime)
        return Binding(get: { max(b.wrappedValue, 1) }, set: { b.wrappedValue = $0 })
    }
}

// MARK: - 图标

extension EhSettings.ReadingDirection {
    var readerSymbol: String {
        switch self {
        case .leftToRight: return "arrow.right.square"
        case .rightToLeft: return "arrow.left.square"
        case .topToBottom: return "arrow.down.square"
        }
    }
}
