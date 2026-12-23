import SwiftUI
import UniformTypeIdentifiers
import EhStorage

/// 高级设置。对应 Android `AdvancedFragment` / `advanced_settings.xml`（网络相关项见 `NetworkSettingsView`）
struct AdvancedSettingsView: View {
    @Environment(AppModel.self) private var model

    @State private var cacheSize: Int64?
    @State private var clearingCache = false
    @State private var confirmClearCache = false
    @State private var confirmImportPreferences = false
    @State private var exportedFile: ExportedFile?
    @State private var exporting = false
    @State private var importKind: ImportKind = .database
    @State private var showImporter = false
    @State private var importingKind: ImportKind?
    @State private var importResult: ImportResult?
    @State private var downloadReport: DownloadReport?

    enum ImportKind: Identifiable {
        case database, androidPreferences
        var id: Self { self }
    }

    struct ExportedFile: Identifiable {
        let url: URL
        let cleanupAfterShare: Bool
        var id: URL { url }
    }

    struct ImportResult: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    var body: some View {
        Form {
            cacheSection
            dataSection
            debugSection
        }
        .navigationTitle("高级")
        .navigationBarTitleDisplayMode(.inline)
        .task { await refreshCacheSize() }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: importKind == .androidPreferences ? [.xml] : Self.databaseTypes) { result in
            switch result {
            case let .success(url):
                if importKind == .androidPreferences { importPreferences(url) } else { importDatabase(url) }
            case let .failure(error):
                model.toast.error(error)
            }
        }
        .alert(importResult?.title ?? "", isPresented: Binding(get: { importResult != nil }, set: { if !$0 { importResult = nil } }),
               presenting: importResult) { _ in
            Button("好") {}
        } message: { r in
            Text(r.message)
        }
        .sheet(item: $downloadReport) { report in DownloadReportView(report: report) }
        .sheet(item: $exportedFile) { file in
            ShareSheet(items: [file.url]) {
                if file.cleanupAfterShare { try? FileManager.default.removeItem(at: file.url) }
                exportedFile = nil
            }
            .ignoresSafeArea()
        }
        .onChange(of: model.router.dismissSheetsTick) { _, _ in
            showImporter = false
            downloadReport = nil
            if let file = exportedFile {
                if file.cleanupAfterShare { try? FileManager.default.removeItem(at: file.url) }
                exportedFile = nil
            }
        }
        .confirmationDialog("清除缓存？", isPresented: $confirmClearCache, titleVisibility: .visible) {
            Button("清除缓存", role: .destructive) { clearCache() }
        } message: {
            Text("将删除缩略图与阅读图片缓存，不影响下载内容。")
        }
        .confirmationDialog("导入 Android 设置？", isPresented: $confirmImportPreferences, titleVisibility: .visible) {
            Button("继续选择文件") {
                importKind = .androidPreferences
                showImporter = true
            }
        } message: {
            Text("导入后将覆盖本机现有的偏好设置（不会修改当前应用锁状态）。")
        }
    }

    static var databaseTypes: [UTType] {
        var types: [UTType] = []
        if let db = UTType(filenameExtension: "db") { types.append(db) }
        types.append(.database)
        types.append(.data)
        return types
    }

    // MARK: 缓存

    @ViewBuilder private var cacheSection: some View {
        Section {
            SettingsPicker("阅读缓存上限", selection: model.binding(\.readCacheSize),
                           options: EhSettings.readCacheSizeOptions, style: .navigationLink) { "\($0) MB" }
            Button(role: .destructive) {
                confirmClearCache = true
            } label: {
                LabeledContent("清除缓存") {
                    if clearingCache || cacheSize == nil {
                        ProgressView()
                    } else if let cacheSize {
                        Text(SettingsFormat.bytes(cacheSize))
                    }
                }
            }
            .disabled(clearingCache || (cacheSize ?? 0) == 0)
        } header: {
            Text("缓存")
        } footer: {
            Text("阅读缓存用于在线阅读时暂存图片，超过上限后自动淘汰最早的图片。")
        }
    }

    private var managedCacheDirectories: [URL] {
        var dirs = [
            model.directories.imageCacheDir,
            model.directories.thumbCacheDir,
            model.directories.tempDir,
            model.directories.httpCacheDir,
        ].compactMap { $0 }
        dirs.append(model.directories.caches.appendingPathComponent("com.xjs.ehviewer.thumbs", isDirectory: true))
        return dirs
    }

    private func refreshCacheSize() async {
        let dirs = managedCacheDirectories
        cacheSize = await Task.detached {
            dirs.reduce(Int64(0)) { $0 + SettingsFormat.directorySize($1) }
        }.value
    }

    private func clearCache() {
        guard !clearingCache else { return }
        clearingCache = true
        AppImagePipeline.clearCaches()
        URLCache.shared.removeAllCachedResponses()
        let imageCache = model.imageCache
        let thumbCacheDir = model.directories.thumbCacheDir
        let tempDir = model.directories.tempDir
        let httpCacheDir = model.directories.httpCacheDir
        let nukeDir = model.directories.caches.appendingPathComponent("com.xjs.ehviewer.thumbs", isDirectory: true)
        cacheSize = nil
        Task {
            // 有活跃导入、导出、归档解压或下载时跳过 tempDir，避免删掉正在使用的暂存文件
            let archiveBusy = await model.archiver.hasRunningTasks
            let tempBusy = model.downloads.hasActiveDownloads || model.downloads.isImporting
                || model.isStorageBusy || model.isMigratingDownloads || archiveBusy
            let dirs = [thumbCacheDir, tempBusy ? nil : tempDir, httpCacheDir].compactMap { $0 }
            await Task.detached {
                imageCache?.clear()
                let fm = FileManager.default
                for dir in dirs + [nukeDir] {
                    for item in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
                        try? fm.removeItem(at: item)
                    }
                }
            }.value
            await refreshCacheSize()
            clearingCache = false
            Haptics.success()
            model.toast.show(tempBusy ? "缓存已清除（已保留正在使用的临时文件）" : "缓存已清除", systemImage: "trash")
        }
    }

    // MARK: 调试

    @ViewBuilder private var debugSection: some View {
        Section {
            Toggle("保存解析错误页面", isOn: model.binding(\.saveParseErrorBody))
        } header: {
            Text("调试")
        } footer: {
            Text("页面解析失败时把 HTML 保存到 文件 › EhViewer › parse_error，便于反馈问题（3 天后自动删除）。")
        }
    }

    // MARK: 数据

    @ViewBuilder private var dataSection: some View {
        Section {
            Button {
                exportData()
            } label: {
                HStack {
                    Label("导出数据", systemImage: "square.and.arrow.up")
                    Spacer()
                    if exporting { ProgressView() }
                }
            }
            .disabled(exporting)
            Button {
                importKind = .database
                showImporter = true
            } label: {
                HStack {
                    Label("导入数据", systemImage: "square.and.arrow.down")
                    Spacer()
                    if importingKind == .database { ProgressView() }
                }
            }
            .disabled(importingKind != nil)
            Button {
                confirmImportPreferences = true
            } label: {
                HStack {
                    Label("导入 Android 设置", systemImage: "gearshape.arrow.triangle.2.circlepath")
                    Spacer()
                    if importingKind == .androidPreferences { ProgressView() }
                }
            }
            .disabled(importingKind != nil)
        } header: {
            Text("数据")
        } footer: {
            Text("导出内容包括下载列表、历史、快速搜索、本地收藏、书签、过滤器、黑名单，与 Android 版 EhViewer 的导出文件兼容，可互相导入。导出后可通过系统面板保存到“文件”或分享给其他设备。\n导入 Android 设置：选择 Android 端 shared_prefs 文件夹中的 com.xjs.ehviewer_preferences.xml。")
        }
    }

    private func exportData() {
        exporting = true
        let db = model.database
        // 隐藏模式下写入临时目录再分享，避免在 Documents/data 留下文件导致“文件”App 露出 EhViewer 目录
        let hidden = model.isDownloadHidden
        let dir = (hidden ? model.directories.tempDir : model.directories.externalDataDir)
            ?? FileManager.default.temporaryDirectory
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd-HH-mm-ss"
        let url = dir.appendingPathComponent("EhViewer-\(f.string(from: Date())).db")
        Task {
            do {
                try await Task.detached { try db.exportDatabase(to: url, includeBlackListAndTags: true) }.value
                exportedFile = ExportedFile(url: url, cleanupAfterShare: hidden)
            } catch {
                model.toast.error(error)
            }
            exporting = false
        }
    }

    private func importDatabase(_ url: URL) {
        guard model.startupError == nil, !model.isMigratingDownloads, !model.downloads.isImporting else {
            Haptics.error()
            importResult = ImportResult(title: "暂无法导入", message: "当前有存储迁移或导入任务正在进行，请稍后再试。")
            return
        }
        importingKind = .database
        let db = model.database
        Task {
            model.beginStorageOperation()
            let access = url.startAccessingSecurityScopedResource()
            defer {
                if access { url.stopAccessingSecurityScopedResource() }
                model.endStorageOperation()
                importingKind = nil
            }
            do {
                let previous = Set(model.downloads.order)
                let s = try await Task.detached { try db.importDatabase(from: url) }.value
                try? model.filter.reload()
                model.downloads.reloadFromDatabase()
                model.downloadTags.refresh(model)
                let added = Set(model.downloads.order).subtracting(previous)
                let files = await model.downloads.checkDownloadFiles(added, archiveDirectory: model.activeArchiveDir)
                var checks = files.filter { $0.gid.flatMap { s.downloadIssues[$0] } == nil }
                for (gid, issue) in s.downloadIssues.sorted(by: { $0.key < $1.key }) {
                    let name = model.downloads.downloadInfo(gid)?.title ?? String(gid)
                    let reason = issue == .identity ? "同编号的画廊身份不同，已保留本机记录" : "目录名无效或存在冲突，未覆盖本机目录"
                    checks.append(.init(.conflict, name: name, gid: gid, detail: reason))
                }
                Haptics.success()
                if checks.isEmpty {
                    importResult = ImportResult(title: "导入完成", message: Self.describe(s))
                } else {
                    downloadReport = DownloadReport(summary: Self.describe(s), checks: checks)
                }
            } catch {
                Haptics.error()
                importResult = ImportResult(title: "导入失败", message: error.localizedDescription)
            }
        }
    }

    static func describe(_ s: EhDatabase.ImportSummary) -> String {
        let rows: [(String, Int)] = [
            ("下载", s.downloads), ("下载标签", s.downloadLabels), ("下载目录名", s.downloadDirnames),
            ("历史", s.history), ("快速搜索", s.quickSearches), ("本地收藏", s.localFavorites),
            ("书签", s.bookmarks), ("过滤器", s.filters), ("黑名单", s.blackList), ("画廊标签", s.galleryTags),
        ]
        let text = rows.filter { $0.1 > 0 }.map { "\($0.0)：\($0.1)" }.joined(separator: "\n")
        if s.downloads > 0 { return text + "\n\n数据库不含图片。若缺少本地文件，请在下载页导入对应目录或 CBZ。" }
        return text.isEmpty ? "没有新增数据。" : text
    }

    private func importPreferences(_ url: URL) {
        importingKind = .androidPreferences
        Task {
            defer { importingKind = nil }
            do {
                let data: Data = try await Task.detached {
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    return try Data(contentsOf: url)
                }.value
                let previousLock = model.settings.enableFingerprint
                let n = try model.settings.importAndroidPreferences(xml: data, keys: EhSettings.portableAndroidKeys)
                // 不静默更改本机应用锁开关，避免无认证开启锁屏导致困扰
                model.settings.enableFingerprint = previousLock
                model.lock.isEnabled = previousLock
                if !model.isSignedIn, model.settings.gallerySite == .ex {
                    model.settings.gallerySite = .e
                }
                model.settingsDidChange(network: true)
                Haptics.success()
                importResult = ImportResult(title: "导入完成", message: "已导入 \(n) 项设置。部分设置需要重启应用后生效。")
            } catch {
                Haptics.error()
                importResult = ImportResult(title: "导入失败", message: error.localizedDescription)
            }
        }
    }
}

/// 系统分享面板（导出后直接弹出，不经过中间的 ShareLink 行）
private struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    var onComplete: () -> Void = {}

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
        vc.completionWithItemsHandler = { _, _, _, _ in onComplete() }
        return vc
    }

    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
