import SwiftUI
import EhStorage
import EhSpider

/// 下载设置。对应 Android `DownloadFragment` / `download_settings.xml`
struct DownloadSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var downloadReport: DownloadReport?
    @State private var showRedundancy = false
    @State private var redundant: [RedundantDownload] = []
    @State private var confirmInvalid = false
    @State private var maintenanceRunning: String?
    @State private var isMigratingStorage = false
    @Environment(\.openURL) private var openURL
    @State private var labels: [String] = []
    @AppStorage(BackgroundDownloads.continuedEnabledKey) private var continueInBackground = true

    var body: some View {
        Form {
            locationSection

            Section("下载") {
                SettingsPicker("同时下载的图片数", selection: model.binding(\.multiThreadDownload),
                               options: EhSettings.multiThreadDownloadOptions) { "\($0) 张" }
                Toggle("下载原图", isOn: model.binding(\.downloadOriginImage))
                SettingsPicker("超时", selection: model.binding(\.downloadTimeout),
                               options: EhSettings.downloadTimeoutOptions, style: .navigationLink) { $0 == 0 ? "默认" : "\($0) 秒" }
                Toggle("优先下载较早加入的画廊", isOn: model.binding(\.downloadOrderAsc))
                labelPicker
            }

            Section {
                if #available(iOS 26, *) {
                    Toggle("切到后台后继续下载", isOn: $continueInBackground)
                        .onChange(of: continueInBackground) { _, on in
                            if on {
                                BackgroundDownloads.startContinuedProcessingIfNeeded()
                            } else {
                                BackgroundDownloads.stopContinuedProcessing()
                            }
                        }
                }
                Toggle("锁屏与通知隐藏画廊标题", isOn: hideLockScreenTitlesBinding)
            } header: {
                Text("后台与通知")
            } footer: {
                if #available(iOS 26, *) {
                    Text("切到后台时系统会在锁屏与灵动岛展示队列进度、速率与预计剩余时间（低电量或资源紧张时可能提前暂停，回到应用后自动继续）。开启“隐藏画廊标题”后仅显示数值进度；未手动修改时随应用锁、隐私遮罩或隐藏下载自动开启。")
                } else {
                    Text("开启“隐藏画廊标题”后，后台下载通知仅显示进度与结果，不暴露画廊名称；未手动修改时随应用锁、隐私遮罩或隐藏下载自动开启。")
                }
            }

            Section {
                SettingsPicker("预加载页数", selection: model.binding(\.preloadImage),
                               options: EhSettings.preloadImageOptions, style: .navigationLink) { "\($0) 页" }
                Toggle("阅读时同步下载", isOn: model.binding(\.syncDownloadWhileReading))
            } header: {
                Text("阅读")
            } footer: {
                Text("“阅读时同步下载”：在线阅读已加入下载的画廊时，加载的图片同时写入下载目录。")
            }

            Section {
                Toggle("删除下载时默认同时删除图片", isOn: model.binding(\.removeImageFiles))
            } header: {
                Text("删除")
            } footer: {
                Text("决定在下载页删除画廊时，确认菜单中的首要删除选项。")
            }

            maintenanceSection
        }
        .navigationTitle("下载")
        .navigationBarTitleDisplayMode(.inline)
        .task { labels = (try? model.database.allDownloadLabels().compactMap(\.label)) ?? [] }
        .onChange(of: model.router.dismissSheetsTick) { _, _ in
            downloadReport = nil
            showRedundancy = false
        }
    }

    // MARK: 下载位置与隐私

    @ViewBuilder private var locationSection: some View {
        let hidden = model.isDownloadHidden
        Section {
            Toggle(isOn: hideDownloadsBinding) {
                Label("在“文件”中隐藏下载", systemImage: "lock.shield")
            }
            .disabled(isMigratingStorage)
            if isMigratingStorage {
                HStack {
                    ProgressView()
                    Text("正在迁移下载文件…").foregroundStyle(.secondary)
                }
            } else if hidden {
                LabeledContent("下载位置") {
                    Text("App 私有存储")
                        .foregroundStyle(.secondary)
                }
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    Text("下载位置")
                        .font(.subheadline)
                    Text("文件 › 我的 \(UIDevice.current.model) › EhViewer › download")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
                if let dir = model.activeDownloadDir {
                    Button {
                        openInFiles(dir)
                    } label: {
                        Label("在“文件”中打开", systemImage: "folder")
                    }
                }
            }
        } header: {
            Text("存储")
        } footer: {
            Text(hidden
                 ? "下载文件保存在 App 私有目录中，“文件”App 与 Finder 不可见，且不计入 iCloud 备份。需要拷出或归档时可在下载页导出 CBZ，或随时关闭此开关切回可见。注意：卸载应用会清除私有目录中的数据。"
                 : "下载的内容可在“文件”App 中浏览、拷贝或删除。开启“在‘文件’中隐藏下载”可将其毫秒级迁入私有存储以保护隐私。")
        }
    }

    private var hideLockScreenTitlesBinding: Binding<Bool> {
        Binding(
            get: {
                _ = model.settingsRevision
                return BackgroundDownloads.shouldHideTitlesOnLockScreen(model: model)
            },
            set: { newValue in
                BackgroundDownloads.setHideTitlesOnLockScreen(newValue)
            }
        )
    }

    private var hideDownloadsBinding: Binding<Bool> {
        Binding(
            get: { model.isDownloadHidden },
            set: { newValue in
                guard newValue != model.isDownloadHidden, !isMigratingStorage else { return }
                toggleHiddenStorage(newValue)
            }
        )
    }

    private func toggleHiddenStorage(_ hidden: Bool) {
        isMigratingStorage = true
        Task {
            defer { isMigratingStorage = false }
            if model.setting(\.enableFingerprint) {
                let reason = hidden ? "将下载内容移至私有存储" : "在“文件”App 中显示下载内容"
                let auth = await AppLockModel.evaluate(reason: reason)
                if case let .failure(msg) = auth {
                    if let msg { model.toast.showError(msg) }
                    return
                }
            }
            do {
                _ = try await model.setDownloadFilesHidden(hidden)
                Haptics.success()
                let base = hidden ? "已隐藏下载内容" : "下载内容已在“文件”App 中可见"
                model.toast.show(base, systemImage: hidden ? "lock.shield" : "folder")
            } catch {
                model.toast.error(error)
            }
        }
    }

    /// 打开“文件”App 并定位到目录
    private func openInFiles(_ dir: URL) {
        var c = URLComponents(url: dir, resolvingAgainstBaseURL: false)
        c?.scheme = "shareddocuments"
        if let url = c?.url {
            openURL(url) { ok in
                if !ok { model.toast.show("无法打开“文件”App", systemImage: "exclamationmark.circle") }
            }
        }
    }

    // MARK: 默认标签

    private enum LabelChoice: Hashable {
        case ask
        case none
        case label(String)
    }

    @ViewBuilder private var labelPicker: some View {
        let binding = Binding<LabelChoice>(
            get: {
                _ = model.setting(\.hasDefaultDownloadLabel)
                guard model.settings.hasDefaultDownloadLabel else { return .ask }
                return model.settings.defaultDownloadLabel.map { .label($0) } ?? .none
            },
            set: { choice in
                switch choice {
                case .ask:
                    model.settings.hasDefaultDownloadLabel = false
                case .none:
                    model.settings.hasDefaultDownloadLabel = true
                    model.settings.defaultDownloadLabel = nil
                case let .label(l):
                    model.settings.hasDefaultDownloadLabel = true
                    model.settings.defaultDownloadLabel = l
                }
                model.settingsDidChange()
            }
        )
        Picker("默认下载标签", selection: binding) {
            Text("使用上次的标签").tag(LabelChoice.ask)
            Text("未分类（默认）").tag(LabelChoice.none)
            ForEach(labels, id: \.self) { Text($0).tag(LabelChoice.label($0)) }
        }
        .pickerStyle(.navigationLink)
    }

    // MARK: 维护

    @ViewBuilder private var maintenanceSection: some View {
        Section {
            Button("更新画廊元数据") {
                run("更新画廊元数据") { await backfillMetadata() }
            }
            .disabled(maintenanceRunning != nil || isMigratingStorage || model.downloads.order.isEmpty)
            Button("恢复下载项") {
                maintenanceRunning = "恢复下载项"
                Task {
                    defer { maintenanceRunning = nil }
                    do { downloadReport = DownloadReport(checks: try await model.restoreDownloadItems()) }
                    catch { model.toast.error(error) }
                }
            }
                .sheet(item: $downloadReport) { report in DownloadReportView(report: report) }
                .disabled(maintenanceRunning != nil || isMigratingStorage)
            Button("清理冗余文件") {
                maintenanceRunning = "扫描冗余文件"
                Task {
                    defer { maintenanceRunning = nil }
                    do {
                        redundant = try await model.redundantDownloads()
                        if redundant.isEmpty { model.toast.show("没有可安全清理的画廊目录", systemImage: "folder") }
                        else { showRedundancy = true }
                    } catch { model.toast.error(error) }
                }
            }
            .disabled(maintenanceRunning != nil || isMigratingStorage || model.startupError != nil)
            .sheet(isPresented: $showRedundancy) {
                NavigationStack {
                    List {
                        Section {
                            ForEach(redundant) { item in
                                VStack(alignment: .leading) {
                                    Text(item.id.lastPathComponent)
                                    Text(SettingsFormat.bytes(item.bytes)).font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                        } header: {
                            Text("共 \(redundant.count) 个目录，\(SettingsFormat.bytes(redundant.reduce(0) { $0 + $1.bytes }))")
                        } footer: {
                            Text("这些画廊未在下载列表中。若要保留，请取消并使用“恢复下载项”。删除后无法撤销。")
                        }
                        Button("删除以上目录", role: .destructive) {
                            showRedundancy = false
                            maintenanceRunning = "清理冗余文件"
                            Task {
                                defer { maintenanceRunning = nil }
                                do {
                                    let n = try await model.cleanRedundantDownloads(redundant)
                                    model.toast.show("已清理 \(n) 个目录", systemImage: "checkmark.circle")
                                } catch { model.toast.error(error) }
                            }
                        }
                    }
                    .navigationTitle("确认清理")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { showRedundancy = false }
                        }
                    }
                }
            }
            Button("清理无效下载") { confirmInvalid = true }
                .disabled(maintenanceRunning != nil || isMigratingStorage || model.downloads.isImporting || model.startupError != nil)
                .confirmationDialog("清理无效下载？", isPresented: $confirmInvalid,
                                    titleVisibility: .visible) {
                    Button("清理", role: .destructive) {
                        run("清理无效下载") {
                            let r = await model.cleanInvalidDownloads()
                            return r.count == 0 ? "没有发现无效下载" : "已清理 \(r.count) 个无效下载"
                        }
                    }
                } message: {
                    Text("将删除空的下载文件夹。对确认缺页的画廊，将删除已下载的图片并重置为未下载。含重复页的目录会保留。")
                }
            if let maintenanceRunning {
                HStack { ProgressView(); Text("正在\(maintenanceRunning)…").foregroundStyle(.secondary) }
            }
        } header: {
            Text("维护")
        } footer: {
            Text("更新画廊元数据：为已有下载补齐标签（不消耗图片额度）并写入 ComicInfo.xml 与 eh-metadata.json（含中文标签）。\n恢复下载项：找回未登记的画廊，检查缺页、文件冲突和失败原因。可手动关联原文件。\n清理冗余文件：核对未入库的画廊目录，确认后删除。含未知文件的目录会保留。\n清理无效下载：删除空的下载文件夹，删除确认缺页的画廊图片并重置为未下载。含重复页的目录会保留。")
        }
    }

    private func backfillMetadata() async -> String {
        let result = await model.backfillAllDownloadMetadata { done, total in
            maintenanceRunning = "更新画廊元数据（\(done)/\(total)）"
        }
        if result.written == 0, result.failed == 0 {
            return "没有找到可更新的本地画廊"
        }
        return result.failed == 0
            ? "已更新 \(result.written) 个画廊的元数据"
            : "已更新 \(result.written) 个画廊，\(result.failed) 个失败"
    }

    private func run(_ name: String, _ op: @escaping @MainActor () async -> String) {
        guard maintenanceRunning == nil else { return }
        maintenanceRunning = name
        Task {
            let msg = await op()
            maintenanceRunning = nil
            model.toast.show(msg, systemImage: "checkmark.circle")
        }
    }
}
