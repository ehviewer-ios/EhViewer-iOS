import SwiftUI
import EhStorage
import EhSpider

/// 下载设置。对应 Android `DownloadFragment` / `download_settings.xml`
struct DownloadSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var downloadReport: DownloadReport?
    @State private var recoveryScan: DownloadRecoveryScan?
    @State private var showRedundancy = false
    @State private var redundant: [RedundantDownload] = []
    @State private var orphanDirnameCount = 0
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
            recoveryScan = nil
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
                maintenanceRunning = "扫描下载目录"
                Task {
                    defer { maintenanceRunning = nil }
                    do {
                        let scan = try await model.scanDownloadRecovery()
                        if scan.uncatalogued.isEmpty {
                            downloadReport = DownloadReport(checks: scan.checks)
                        } else {
                            recoveryScan = scan
                        }
                    } catch { model.toast.error(error) }
                }
            }
            .sheet(item: $recoveryScan) { scan in
                DownloadRecoveryConfirmSheet(scan: scan) { report in
                    recoveryScan = nil
                    if let report { downloadReport = report }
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
                        orphanDirnameCount = try await model.orphanDownloadDirnameCount()
                        if redundant.isEmpty, orphanDirnameCount == 0 {
                            model.toast.show("没有可安全清理的画廊目录或残留映射", systemImage: "folder")
                        } else {
                            showRedundancy = true
                        }
                    } catch { model.toast.error(error) }
                }
            }
            .disabled(maintenanceRunning != nil || isMigratingStorage || model.startupError != nil)
            .sheet(isPresented: $showRedundancy) {
                NavigationStack {
                    List {
                        if !redundant.isEmpty {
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
                        }
                        if orphanDirnameCount > 0 {
                            Section {
                                LabeledContent("残留目录映射") {
                                    Text("\(orphanDirnameCount) 条")
                                        .foregroundStyle(.secondary)
                                }
                            } footer: {
                                Text("仅清理数据库中不再对应下载列表的目录映射记录，不删除磁盘文件。")
                            }
                        }
                        Button(redundant.isEmpty ? "清理残留映射" : "确认清理", role: .destructive) {
                            showRedundancy = false
                            maintenanceRunning = "清理冗余文件"
                            let approved = redundant
                            Task {
                                defer { maintenanceRunning = nil }
                                do {
                                    let r = try await model.cleanRedundantDownloads(approved, cleanOrphanDirnames: true)
                                    let parts = [
                                        r.directories > 0 ? "\(r.directories) 个目录" : nil,
                                        r.mappings > 0 ? "\(r.mappings) 条残留映射" : nil,
                                    ].compactMap { $0 }
                                    let msg = parts.isEmpty ? "没有可清理的项目" : "已清理 \(parts.joined(separator: "、"))"
                                    model.toast.show(msg, systemImage: "checkmark.circle")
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
            Text("更新画廊元数据：为已有下载补齐缺失信息与标签（不消耗图片额度）并写入 ComicInfo.xml 与 eh-metadata.json（含中文标签）。\n恢复下载项：先检查已有记录的文件状态，再分类展示未入库的完整目录与缺页残片供勾选恢复或清理。\n清理冗余文件：核对未入库的画廊目录与数据库残留目录映射，确认后清理。含未知文件的目录会保留。\n清理无效下载：删除空的下载文件夹，删除确认缺页的画廊图片并重置为未下载。含重复页的目录会保留。")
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

/// 「恢复下载项」发现未入库目录时的分类确认页：默认选中完整目录，不选中缺页残片，支持勾选恢复或清理未选目录。
private struct DownloadRecoveryConfirmSheet: View {
    @Environment(AppModel.self) private var model
    let scan: DownloadRecoveryScan
    let onFinish: (DownloadReport?) -> Void

    @State private var items: [UncataloguedDownload]
    @State private var selectedGids: Set<Int64>
    @State private var busyMessage: String?
    @State private var confirmCleanUnselected = false
    @State private var cleanedCount = 0

    init(scan: DownloadRecoveryScan, onFinish: @escaping (DownloadReport?) -> Void) {
        self.scan = scan
        self.onFinish = onFinish
        _items = State(initialValue: scan.uncatalogued)
        _selectedGids = State(initialValue: Set(scan.completeItems.map(\.gid)))
    }

    private var completeItems: [UncataloguedDownload] { items.filter(\.isComplete) }
    private var incompleteItems: [UncataloguedDownload] { items.filter { !$0.isComplete } }
    private var selectedItems: [UncataloguedDownload] { items.filter { selectedGids.contains($0.gid) } }
    private var unselectedItems: [UncataloguedDownload] { items.filter { !selectedGids.contains($0.gid) } }

    var body: some View {
        NavigationStack {
            List {
                if let busyMessage {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text(busyMessage).foregroundStyle(.secondary)
                        }
                    }
                }
                if !completeItems.isEmpty {
                    Section {
                        ForEach(completeItems) { row($0) }
                    } header: {
                        sectionHeader("完整画廊目录（\(completeItems.count)）", group: completeItems)
                    } footer: {
                        Text("页面完整但不在下载列表中，已默认选中恢复。")
                    }
                }
                if !incompleteItems.isEmpty {
                    Section {
                        ForEach(incompleteItems) { row($0) }
                    } header: {
                        sectionHeader("缺页目录 / 疑似残留（\(incompleteItems.count)）", group: incompleteItems)
                    } footer: {
                        Text("页面不完整且未在下载列表中，默认不恢复。可按需勾选恢复，或点击下方按钮直接清理未选目录。")
                    }
                }
                if !unselectedItems.isEmpty {
                    Section {
                        Button("清理未选残留目录（\(unselectedItems.count)）", role: .destructive) {
                            confirmCleanUnselected = true
                        }
                        .disabled(busyMessage != nil)
                    } footer: {
                        let bytes = unselectedItems.reduce(0) { $0 + $1.bytes }
                        Text("未选目录共占 \(SettingsFormat.bytes(bytes))。仅删除无未知文件的画廊目录与孤儿映射。")
                    }
                }
            }
            .navigationTitle("发现未入库目录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { onFinish(nil) }
                        .disabled(busyMessage != nil)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if selectedItems.isEmpty {
                        Button("查看检查结果") { finishWithChecks(scan.checks) }
                            .disabled(busyMessage != nil)
                    } else {
                        Button("恢复已选（\(selectedItems.count)）") { restoreSelected() }
                            .disabled(busyMessage != nil)
                    }
                }
            }
            .confirmationDialog("清理 \(unselectedItems.count) 个未选残留目录？",
                                isPresented: $confirmCleanUnselected,
                                titleVisibility: .visible) {
                Button("删除 \(unselectedItems.count) 个目录", role: .destructive) {
                    cleanUnselected()
                }
            } message: {
                let bytes = unselectedItems.reduce(0) { $0 + $1.bytes }
                Text("将删除磁盘上的 \(unselectedItems.count) 个未选画廊目录（共 \(SettingsFormat.bytes(bytes))）及对应残留映射，不影响已入库下载与含未知文件的目录。删除后无法撤销。")
            }
        }
        .interactiveDismissDisabled(busyMessage != nil)
    }

    private func sectionHeader(_ title: String, group: [UncataloguedDownload]) -> some View {
        let groupGids = Set(group.map(\.gid))
        let allSelected = !groupGids.isEmpty && groupGids.isSubset(of: selectedGids)
        return HStack {
            Text(title)
            Spacer()
            Button(allSelected ? "取消全选" : "全选") {
                if allSelected { selectedGids.subtract(groupGids) }
                else { selectedGids.formUnion(groupGids) }
            }
            .font(.footnote)
            .textCase(nil)
            .disabled(busyMessage != nil)
        }
    }

    private func row(_ item: UncataloguedDownload) -> some View {
        let selected = selectedGids.contains(item.gid)
        return Button {
            if selected { selectedGids.remove(item.gid) }
            else { selectedGids.insert(item.gid) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    .font(.title3)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.displayTitle)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Text(subtitle(for: item))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(busyMessage != nil)
    }

    private func subtitle(for item: UncataloguedDownload) -> String {
        let pageText = item.pages > 0
            ? (item.isComplete ? "\(item.pages) 页" : "已有 \(item.finished) / \(item.pages) 页")
            : "已有 \(item.finished) 页"
        return "\(pageText) · \(SettingsFormat.bytes(item.bytes))"
    }

    private func finishWithChecks(_ checks: [DownloadCheck]) {
        let summary = cleanedCount > 0 ? "已清理 \(cleanedCount) 个未选残留目录" : ""
        onFinish(DownloadReport(summary: summary, checks: checks))
    }

    private func restoreSelected() {
        let targets = selectedItems
        guard !targets.isEmpty else {
            finishWithChecks(scan.checks)
            return
        }
        busyMessage = "正在恢复 \(targets.count) 个画廊…"
        Task {
            defer { busyMessage = nil }
            do {
                let restored = try await model.restoreUncataloguedDownloads(targets)
                finishWithChecks(scan.checks + restored)
            } catch {
                model.toast.error(error)
            }
        }
    }

    private func cleanUnselected() {
        let targets = unselectedItems
        guard !targets.isEmpty else { return }
        busyMessage = "正在清理 \(targets.count) 个残留目录…"
        Task {
            defer { busyMessage = nil }
            do {
                let removed = try await model.cleanUncataloguedDownloads(targets)
                cleanedCount += removed
                let removedGids = Set(targets.filter { !FileManager.default.fileExists(atPath: $0.dirURL.path) }.map(\.gid))
                items.removeAll { removedGids.contains($0.gid) }
                selectedGids.subtract(removedGids)
                Haptics.success()
                let skipped = targets.count - removed
                let message = skipped > 0
                    ? "已清理 \(removed) 个残留目录，另有 \(skipped) 个因含未知文件已保留"
                    : "已清理 \(removed) 个残留目录"
                model.toast.show(message, systemImage: "checkmark.circle")
                if items.isEmpty {
                    finishWithChecks(scan.checks)
                }
            } catch {
                model.toast.error(error)
            }
        }
    }
}
