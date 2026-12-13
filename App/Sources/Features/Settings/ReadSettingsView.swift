import SwiftUI
import EhStorage

/// 阅读设置。对应 Android `ReadFragment` / `read_settings.xml`
struct ReadSettingsView: View {
    @Environment(AppModel.self) private var model

    private var isVertical: Bool {
        model.setting(\.readingDirection) == .topToBottom
    }

    private var autoIntervalBinding: Binding<Int> {
        let b = model.binding(\.startTransferTime)
        return Binding(get: { max(b.wrappedValue, 1) }, set: { b.wrappedValue = $0 })
    }

    var body: some View {
        Form {
            Section {
                SettingsPicker("阅读方向", selection: model.binding(\.readingDirection),
                               options: EhSettings.ReadingDirection.allCases) { $0.title }
                SettingsPicker("缩放方式", selection: model.binding(\.pageScaling),
                               options: EhSettings.PageScaling.allCases) { $0.title }
                    .disabled(isVertical)
                SettingsPicker("起始位置", selection: model.binding(\.startPosition),
                               options: EhSettings.StartPosition.allCases) { $0.title }
                    .disabled(isVertical)
                if UIDevice.current.userInterfaceIdiom == .pad {
                    Toggle("横屏双页阅读", isOn: model.binding(\.landscapeSpreads)).disabled(isVertical)
                }
                Toggle("显示页间距", isOn: model.binding(\.showPageInterval))
            } header: {
                Text("版式")
            } footer: {
                if isVertical {
                    Text("条漫模式下图片默认适应宽度连续滚动，缩放方式与起始位置不适用。")
                } else if UIDevice.current.userInterfaceIdiom == .pad {
                    Text("横屏且窗口足够宽时，每屏显示两页。按方向键或空格翻页，按 Home 或 End 跳到首尾。")
                }
            }

            Section {
                Stepper(value: autoIntervalBinding, in: 1...15) {
                    LabeledContent("自动翻页间隔") { Text("\(max(model.setting(\.startTransferTime), 1)) 秒") }
                }
                Toggle("音量键翻页", isOn: model.binding(\.volumePage))
                if model.setting(\.volumePage) {
                    Toggle("反转音量键", isOn: model.binding(\.reverseVolumePage))
                }
            } header: {
                Text("翻页")
            } footer: {
                Text("默认音量增为上一页、音量减为下一页（开启“反转音量键”后对调）。音量键翻页会占用系统音量键，外接键盘可用方向键或空格键翻页。")
            }

            Section {
                if UIDevice.current.userInterfaceIdiom == .phone {
                    SettingsPicker("屏幕方向", selection: model.binding(\.screenRotation,
                                                                    get: { $0 == .sensor ? .default : $0 },
                                                                    set: { $0 }),
                                   options: EhSettings.ScreenRotation.iosOptions) { $0.title }
                }
                Toggle("保持屏幕常亮", isOn: model.binding(\.keepScreenOn))
                Toggle("全屏阅读", isOn: model.binding(\.readingFullscreen))
            } header: {
                Text("屏幕")
            } footer: {
                if UIDevice.current.userInterfaceIdiom == .phone {
                    Text("“屏幕方向”在阅读器内锁定方向；控制中心的竖排方向锁定优先。全屏阅读会隐藏状态栏。")
                } else {
                    Text("全屏阅读会隐藏状态栏。")
                }
            }

            Section("信息栏") {
                Toggle("显示时间", isOn: model.binding(\.showClock))
                Toggle("显示进度", isOn: model.binding(\.showProgress))
                Toggle("显示电量", isOn: model.binding(\.showBattery))
            }

            ReadingLightnessSection()
        }
        .navigationTitle("阅读")
        .navigationBarTitleDisplayMode(.inline)
    }
}
