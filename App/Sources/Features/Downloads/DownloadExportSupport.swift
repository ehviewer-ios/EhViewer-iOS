import SwiftUI
import UIKit
import UniformTypeIdentifiers
import EhCore
import EhStorage
import EhSpider

/// 导出 CBZ 请求（承载待导出的画廊列表）
struct CBZExportRequest: Identifiable {
    let id = UUID()
    let infos: [DownloadInfo]
    /// 跳过的未完成项数
    let skippedUnfinished: Int
}

/// 单本导出的分享临时文件包装（分享结束后删除临时目录）
struct SharedCBZFile: Identifiable {
    let id = UUID()
    let url: URL
    let cleanupDirectory: URL
}

extension CBZExportNaming {
    var displayTitle: String {
        switch self {
        case .artistTitle: return "[作者] 标题.cbz"
        case .titleOnly: return "标题.cbz"
        case .gidTitle: return "ID-标题.cbz"
        }
    }
}

/// 组装导出项与单本分享打包
@MainActor
enum DownloadCBZExportHelper {
    /// 纯内存判断项是否具备导出资格（供列表与菜单渲染使用，避免滚动时同步查库与扫盘；点击导出时再校验文件存在）
    static func isEligibleForExport(_ info: DownloadInfo) -> Bool {
        DownloadManager.isLocalArchive(info) || DownloadDisplay.isLocal(info) || info.state == DownloadInfo.stateFinish
    }

    /// 判断画廊是否具备可导出的本地文件
    static func canExport(_ info: DownloadInfo, model: AppModel) -> Bool {
        var archives = DownloadDisplay.archiveIndex(model)
        return sourceURL(for: info, model: model, archives: &archives) != nil
    }

    private static func sourceURL(for info: DownloadInfo, model: AppModel, archives: inout DownloadArchiveIndex) -> URL? {
        if DownloadManager.isLocalArchive(info) {
            guard let file = try? archives.url(for: info), FileManager.default.fileExists(atPath: file.path) else { return nil }
            return file
        }
        guard DownloadDisplay.isLocal(info) || info.state == DownloadInfo.stateFinish else { return nil }
        return model.downloads.downloadDirectory(for: info.gid)
    }

    /// 构造批量导出请求（自动过滤未完成或缺失目录的项）
    static func makeRequest(from infos: [DownloadInfo], model: AppModel) -> CBZExportRequest {
        var archives = DownloadDisplay.archiveIndex(model)
        let ready = infos.filter { sourceURL(for: $0, model: model, archives: &archives) != nil }
        return CBZExportRequest(infos: ready, skippedUnfinished: max(infos.count - ready.count, 0))
    }

    /// 将 `DownloadInfo` 列表组装为 `CBZExportItem`（读取数据库中的 `Gallery_Tags`）
    static func buildItems(from infos: [DownloadInfo], model: AppModel) -> [CBZExportItem] {
        let gids = infos.map(\.gid)
        let tagRows = (try? model.database.galleryTags(gids: gids)) ?? []
        let tagsByGid = Dictionary(tagRows.map { ($0.gid, $0) }, uniquingKeysWith: { _, b in b })
        var archives = DownloadDisplay.archiveIndex(model)
        return infos.compactMap { info in
            guard let url = sourceURL(for: info, model: model, archives: &archives) else { return nil }
            return CBZExportItem(info: info, sourceURL: url, isArchive: DownloadManager.isLocalArchive(info),
                                 tags: tagsByGid[info.gid])
        }
    }

    /// 生成单本临时 CBZ（用于系统分享面板：AirDrop / 保存到文件 / 用其他阅读器打开）
    static func prepareSingleShare(_ info: DownloadInfo, model: AppModel) async throws -> SharedCBZFile {
        guard !model.isMigratingDownloads else {
            throw DownloadStorageMigrator.MigrationError.busy
        }
        model.beginStorageOperation()
        defer { model.endStorageOperation() }
        guard let item = buildItems(from: [info], model: model).first else {
            throw SpiderImportError.noImages
        }
        let options = CBZExportOptions(
            naming: model.settings.cbzExportNaming,
            groupByLabel: false,
            preferJapaneseTitle: model.settings.showJpnTitle,
            site: model.settings.gallerySite
        )
        let filename = GalleryCBZExporter.recommendedFilename(for: item.info, tags: item.tags, options: options)
        let baseTemp = (model.directories.tempDir ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("cbz-share-\(UUID().uuidString)", isDirectory: true)
        let stagingDir = model.directories.tempDir ?? FileManager.default.temporaryDirectory
        let dest = baseTemp.appendingPathComponent(filename)
        let translation = model.tagTranslation

        let written = try await Task.detached(priority: .userInitiated) {
            try GalleryCBZExporter.exportItem(
                item,
                to: dest,
                options: options,
                translation: translation,
                tempDirectory: stagingDir
            )
        }.value
        return SharedCBZFile(url: written, cleanupDirectory: baseTemp)
    }
}

/// 批量导出 CBZ 选项与进度弹窗（支持直接导出到“文件”App、NAS SMB 目录或外接硬盘）
struct CBZExportSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let request: CBZExportRequest

    @State private var naming: CBZExportNaming = .artistTitle
    @State private var groupByLabel = true
    @State private var showFolderPicker = false
    @State private var progress: CBZExportProgress?
    @State private var exportTask: Task<Void, Never>?
    @State private var summary: CBZExportSummary?
    @State private var errorMessage: String?

    private var isExporting: Bool { exportTask != nil }

    private var previewFilename: String? {
        guard let first = request.infos.first else { return nil }
        let tags = try? model.database.galleryTags(gids: [first.gid]).first
        let options = CBZExportOptions(
            naming: naming,
            groupByLabel: groupByLabel,
            preferJapaneseTitle: model.setting(\.showJpnTitle),
            site: model.site
        )
        return GalleryCBZExporter.recommendedFilename(for: first, tags: tags, options: options)
    }

    var body: some View {
        NavigationStack {
            Form {
                if let summary {
                    resultSection(summary)
                } else {
                    optionsSection
                    if let progress {
                        progressSection(progress)
                    }
                    if let errorMessage {
                        Section {
                            Label(errorMessage, systemImage: "exclamationmark.circle")
                                .foregroundStyle(.red)
                                .font(.footnote)
                        }
                    }
                }
            }
            .navigationTitle("导出为 CBZ")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(isExporting)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if isExporting {
                        Button("取消导出", role: .destructive) {
                            exportTask?.cancel()
                        }
                    } else {
                        Button(summary == nil ? "取消" : "完成") { dismiss() }
                    }
                }
                if summary == nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("选择位置") {
                            showFolderPicker = true
                        }
                        .fontWeight(.semibold)
                        .disabled(isExporting || request.infos.isEmpty)
                    }
                }
            }
            .sheet(isPresented: $showFolderPicker) {
                FolderPickerView { url in
                    startExport(to: url)
                }
                .ignoresSafeArea()
            }
            .onAppear {
                naming = model.settings.cbzExportNaming
                groupByLabel = model.settings.cbzExportGroupByLabel
            }
            .onChange(of: naming) { _, newValue in
                model.settings.cbzExportNaming = newValue
                model.settingsDidChange()
            }
            .onChange(of: groupByLabel) { _, newValue in
                model.settings.cbzExportGroupByLabel = newValue
                model.settingsDidChange()
            }
        }
    }

    @ViewBuilder
    private var optionsSection: some View {
        Section {
            LabeledContent("可导出画廊") {
                Text("\(request.infos.count) 本")
                    .monospacedDigit()
            }
            if request.skippedUnfinished > 0 {
                LabeledContent("已跳过未完成") {
                    Text("\(request.skippedUnfinished) 本")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        }

        Section {
            Picker("文件命名", selection: $naming) {
                ForEach(CBZExportNaming.allCases, id: \.self) { style in
                    Text(style.displayTitle).tag(style)
                }
            }
            .disabled(isExporting)

            if request.infos.count > 1 {
                Toggle("按下载标签分文件夹", isOn: $groupByLabel)
                    .disabled(isExporting)
            }
        } header: {
            Text("格式选项")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if let previewFilename {
                    Text("示例：\(previewFilename)")
                }
                Text("采用无压缩 CBZ 封装，内置标准 ComicInfo.xml（英文命名空间标签 + 中文标签摘要）与 eh-metadata.json，可直接导入 Komga、Kavita、LANraragi、Panels 或另一台设备的 EhViewer。支持直接导出到“文件”中挂载的 NAS（SMB）或外接硬盘。")
            }
        }
    }

    @ViewBuilder
    private func progressSection(_ p: CBZExportProgress) -> some View {
        Section("正在导出") {
            VStack(alignment: .leading, spacing: 8) {
                ProgressView(value: Double(p.current), total: Double(max(p.total, 1)))
                HStack {
                    Text(p.currentTitle)
                        .font(.footnote)
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(p.current)/\(p.total)")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private func resultSection(_ s: CBZExportSummary) -> some View {
        Section {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(s.cancelled ? "导出已取消" : "导出完成")
                        .font(.headline)
                    Text("成功导出 \(s.exported) 本 CBZ" + (s.failures.isEmpty ? "" : "，\(s.failures.count) 本失败"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: s.failures.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(s.failures.isEmpty ? .green : .orange)
            }
            .padding(.vertical, 4)
        }

        if !s.failures.isEmpty {
            Section("失败详情") {
                ForEach(s.failures, id: \.self) { msg in
                    Text(msg)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func startExport(to folderURL: URL) {
        errorMessage = nil
        guard !model.isMigratingDownloads else {
            errorMessage = DownloadStorageMigrator.MigrationError.busy.localizedDescription
            return
        }
        let items = DownloadCBZExportHelper.buildItems(from: request.infos, model: model)
        guard !items.isEmpty else {
            errorMessage = "没有找到可导出的本地图片文件。"
            return
        }
        let options = CBZExportOptions(
            naming: naming,
            groupByLabel: groupByLabel,
            preferJapaneseTitle: model.settings.showJpnTitle,
            site: model.settings.gallerySite
        )
        let translation = model.tagTranslation
        let tempDir = model.directories.tempDir ?? FileManager.default.temporaryDirectory

        progress = CBZExportProgress(current: 0, total: items.count, currentTitle: "准备中…")
        exportTask = Task {
            model.beginStorageOperation()
            defer { model.endStorageOperation() }
            let scoped = folderURL.startAccessingSecurityScopedResource()
            defer { if scoped { folderURL.stopAccessingSecurityScopedResource() } }

            let result = await GalleryCBZExporter.exportBatch(
                items: items,
                to: folderURL,
                options: options,
                translation: translation,
                tempDirectory: tempDir
            ) { p in
                Task { @MainActor in
                    self.progress = p
                }
            }
            self.exportTask = nil
            self.progress = nil
            self.summary = result
            if result.failures.isEmpty, !result.cancelled {
                Haptics.success()
            }
        }
    }
}

/// 系统文件夹选择器（支持本机“文件”、iCloud Drive、已挂载的 SMB NAS 与外接硬盘）
private struct FolderPickerView: UIViewControllerRepresentable {
    var onPick: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let vc = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        vc.allowsMultipleSelection = false
        vc.delegate = context.coordinator
        return vc
    }

    func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        init(onPick: @escaping (URL) -> Void) { self.onPick = onPick }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let url = urls.first { onPick(url) }
        }
    }
}

/// 分享单个 CBZ 文件的系统面板
struct CBZShareSheet: UIViewControllerRepresentable {
    let url: URL
    var onComplete: () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let vc = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        vc.completionWithItemsHandler = { _, _, _, _ in onComplete() }
        return vc
    }

    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
