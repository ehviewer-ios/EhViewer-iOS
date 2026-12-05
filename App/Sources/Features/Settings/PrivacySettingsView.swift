import SwiftUI
import EhStorage

/// 隐私与安全。对应 Android `PrivacyFragment` / `privacy_settings.xml`：
/// 图案锁 → 系统认证（Face ID / Touch ID / 设备密码）；FLAG_SECURE → 后台隐私遮罩
struct PrivacySettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(AppLockModel.self) private var lock: AppLockModel?
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(AppLockModel.graceSecondsKey) private var graceSeconds = 0
    @State private var authenticating = false
    /// 认证进行中的目标状态，避免开关先弹回再切换的视觉抖动
    @State private var pendingLockState: Bool?
    @State private var migratingStorage = false
    /// 设备是否设置了锁屏密码与当前生物识别状态（从系统设置返回时刷新）
    @State private var canAuthenticate = AppLockModel.canAuthenticate
    @State private var biometry = AppLockModel.queryBiometry()

    var body: some View {
        let lockOn = model.setting(\.enableFingerprint)
        Form {
            Section {
                HStack {
                    Toggle(isOn: lockBinding) {
                        Label("应用锁", systemImage: biometry.systemImage)
                    }
                    // 未设置设备密码时不能开启；已开启的仍允许关闭
                    .disabled(authenticating || (!canAuthenticate && !lockOn))
                    if authenticating {
                        ProgressView().padding(.leading, 6)
                    }
                }
                if lockOn {
                    Picker(selection: $graceSeconds) {
                        ForEach(AppLockModel.graceOptions, id: \.self) { Text(AppLockModel.graceTitle($0)).tag($0) }
                    } label: {
                        Label("自动锁定", systemImage: "timer")
                    }
                    .pickerStyle(.navigationLink)
                }
                if canAuthenticate, biometry.biometryUnavailableReason != nil {
                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    } label: {
                        Label("前往应用设置管理生物识别权限", systemImage: "gear")
                    }
                }
            } footer: {
                lockFooter(biometry: biometry, lockOn: lockOn)
            }

            Section {
                Toggle(isOn: lockOn ? .constant(true) : model.binding(\.enabledSecurity)) {
                    Label("后台隐私遮罩", systemImage: "eye.slash")
                }
                .disabled(lockOn)
            } footer: {
                Text(lockOn
                     ? "切换到其他应用时遮住画面，多任务界面中不显示内容。应用锁开启时始终启用。"
                     : "切换到其他应用时遮住画面，多任务界面中不显示内容。")
            }

            Section {
                Toggle(isOn: hideDownloadsBinding) {
                    Label("在“文件”中隐藏下载", systemImage: "lock.shield")
                }
                .disabled(migratingStorage)
                if migratingStorage {
                    HStack {
                        ProgressView()
                        Text("正在迁移下载文件…").foregroundStyle(.secondary)
                    }
                }
            } footer: {
                Text("将已下载的画廊保存在 App 私有目录中，“文件”App、系统搜索与 iCloud 备份中均不可见。需要归档或传给其他设备时，可在下载页直接导出 CBZ。")
            }
        }
        .navigationTitle("隐私与安全")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                canAuthenticate = AppLockModel.canAuthenticate
                biometry = AppLockModel.queryBiometry()
                lock?.refreshBiometry()
            }
        }
    }

    @ViewBuilder
    private func lockFooter(biometry: AppLockModel.Biometry, lockOn: Bool) -> some View {
        if !canAuthenticate {
            Text("此设备未设置锁屏密码，无法使用应用锁。请先在系统“设置” › “面容 ID 与密码”（或“触控 ID 与密码”）中开启设备密码。")
        } else {
            let unlock = biometry.isBiometric ? "使用 \(biometry.name) 或设备密码解锁" : "输入设备密码解锁"
            let base: String = {
                if lockOn {
                    return graceSeconds <= 0
                        ? "启动或从后台返回时需要\(unlock)。"
                        : "启动时，或离开超过 \(AppLockModel.graceTitle(graceSeconds))后返回时，需要\(unlock)。"
                }
                return "启动或从后台返回时需要\(unlock)。"
            }()
            if let reason = biometry.biometryUnavailableReason {
                Text("\(base)\n\(reason)")
            } else {
                Text(base)
            }
        }
    }

    /// 开启与关闭都需要先通过一次认证
    private var lockBinding: Binding<Bool> {
        Binding(
            get: { pendingLockState ?? model.setting(\.enableFingerprint) },
            set: { newValue in
                guard newValue != model.settings.enableFingerprint, !authenticating else { return }
                authenticating = true
                pendingLockState = newValue
                Task {
                    let reason = newValue ? "启用应用锁" : "关闭应用锁"
                    let result = await AppLockModel.evaluate(reason: reason)
                    authenticating = false
                    pendingLockState = nil
                    switch result {
                    case .success:
                        apply(newValue)
                        Haptics.success()
                    case .unavailable:
                        canAuthenticate = false
                        // 设备密码已被移除：允许直接关闭，无法开启
                        if !newValue { apply(false) }
                    case let .failure(message):
                        if let message { model.toast.showError(message) }
                    }
                }
            }
        )
    }

    private func apply(_ enabled: Bool) {
        model.settings.enableFingerprint = enabled
        model.settingsDidChange()
        lock?.isEnabled = enabled
    }

    private var hideDownloadsBinding: Binding<Bool> {
        Binding(
            get: { model.isDownloadHidden },
            set: { newValue in
                guard newValue != model.isDownloadHidden, !migratingStorage else { return }
                migratingStorage = true
                Task {
                    defer { migratingStorage = false }
                    if model.setting(\.enableFingerprint) {
                        let reason = newValue ? "将下载内容移至私有存储" : "在“文件”App 中显示下载内容"
                        let auth = await AppLockModel.evaluate(reason: reason)
                        if case let .failure(msg) = auth {
                            if let msg { model.toast.showError(msg) }
                            return
                        }
                    }
                    do {
                        _ = try await model.setDownloadFilesHidden(newValue)
                        Haptics.success()
                        model.toast.show(
                            newValue ? "已隐藏下载内容" : "下载内容已在“文件”App 中可见",
                            systemImage: newValue ? "lock.shield" : "folder"
                        )
                    } catch {
                        model.toast.error(error)
                    }
                }
            }
        )
    }
}
