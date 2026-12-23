import SwiftUI
import UIKit
import EhCore
import EhStorage
import EhSpider

/// 下载标签页。对应 Android `DownloadsScene`（+ part/DownloadAdapter、DownloadBatchActions、DownloadSearchController、
/// DownloadArchiveImporter / DownloadAlbumImporter）与 `DownloadLabelsScene`：
/// 标签筛选（标题菜单）、状态 / 分类筛选、排序、搜索、行内进度与速度、左滑删除（可选删除文件）、
/// 右滑 / 按钮 开始与暂停、多选批量、全部开始 / 全部暂停、拖动排序、归档下载进度、导入（zip / 文件夹 / Android 下载目录）。
struct DownloadsTab: View {
    @Environment(AppModel.self) private var model
    @State private var path = NavigationPath()

    @AppStorage("downloads_label_filter") private var labelFilterRaw = ""
    @AppStorage("downloads_sort_order") private var sortRaw = DownloadSortOrder.default.rawValue
    @AppStorage("downloads_show_size") private var showSize = false
    @State private var stateFilter: DownloadStateFilter = .all
    @State private var categoryFilter: Int?
    /// 搜索：编辑中按输入实时筛选；提交后收起搜索框，按已提交的搜索词筛选（与浏览页的搜索一致）
    @State private var search = SubmittedSearchState()
    @State private var committedQuery = ""
    @State private var tagSuggestions: [DownloadTagSuggestion] = []
    @State private var suggestTask: Task<Void, Never>?
    @State private var searchIndex = DownloadSearch()
    @State private var searchResult: (request: DownloadSearch.Request, gids: [Int64])?

    @State private var editMode: EditMode = .inactive
    @State private var selection = Set<Int64>()
    @State private var pendingDelete: [Int64]?
    @State private var confirmResetProgress = false
    @State private var showLabels = false

    @State private var importKind: DownloadImportKind?
    @State private var showImporter = false
    @State private var isImporting = false
    @State private var downloadReport: DownloadReport?
    @State private var exportRequest: CBZExportRequest?
    @State private var sharedCBZ: SharedCBZFile?
    @State private var isPreparingShare = false
    @State private var isMigratingPrivacy = false
    private enum QueueToolbarAction: Equatable {
        case pauseAll
        case startAll
    }

    /// 开始 / 暂停触感
    @State private var controlTick = 0
    @State private var displayedQueueSummary: DownloadQueueSummarySnapshot?
    @State private var queueToolbarAction: QueueToolbarAction?
    @State private var hasSyncedQueueUI = false

    @State private var archiveTasks = ArchiveTasksModel()
    @State private var sizes = DownloadSizeCache()

    private var downloads: DownloadManager { model.downloads }

    var body: some View {
        let request = searchRequest
        let visible = items
        let currentSummary = currentQueueSummary
        let currentToolbarAction = currentQueueToolbarAction
        let effectiveSummary = hasSyncedQueueUI ? displayedQueueSummary : currentSummary
        let effectiveToolbarAction = hasSyncedQueueUI ? queueToolbarAction : currentToolbarAction
        NavigationStack(path: $path) {
            content(visible, queueSummary: effectiveSummary)
                .safeAreaInset(edge: .top, spacing: 0) {
                    if search.isPresented, !tagSuggestions.isEmpty {
                        DownloadTagSuggestionList(suggestions: tagSuggestions) { s in
                            search.text = TagSuggestionHelper.completion(of: search.text, withTag: s.tag)
                        }
                    }
                }
                .navigationTitle(navigationTitleText)
                .navigationBarTitleDisplayMode(.inline)
                .toolbarTitleMenu {
                    if !isEditing { labelMenu }
                }
                .toolbar { toolbarContent(visible, queueAction: effectiveToolbarAction) }
                .toolbar(isEditing ? .hidden : .automatic, for: .tabBar)
                .submittedSearch(search, committed: { committedQuery }, prompt: "搜索标题或标签",
                                 resultText: visible.isEmpty ? nil : "\(visible.count) 项",
                                 onSubmit: { committedQuery = $0.trimmingCharacters(in: .whitespacesAndNewlines) },
                                 onClear: { committedQuery = "" },
                                 onEdit: { updateTagSuggestions($0) },
                                 onEndEditing: {
                                     suggestTask?.cancel()
                                     tagSuggestions = []
                                 })
                .environment(\.editMode, $editMode)
                .disabled(model.isMigratingDownloads)
                .confirmationDialog(deleteTitle, isPresented: deleteDialogBinding, titleVisibility: .visible) {
                    if model.setting(\.removeImageFiles) {
                        Button("删除下载及文件", role: .destructive) { performDelete(deleteFiles: true) }
                        Button("仅从列表中移除") { performDelete(deleteFiles: false) }
                    } else {
                        Button("仅从列表中移除") { performDelete(deleteFiles: false) }
                        Button("同时删除图片文件", role: .destructive) { performDelete(deleteFiles: true) }
                    }
                } message: {
                    Text(deleteMessage)
                }
                .confirmationDialog("重置所有下载的阅读进度？", isPresented: $confirmResetProgress,
                                    titleVisibility: .visible) {
                    Button("重置", role: .destructive) {
                        Task {
                            await downloads.resetAllReadingProgress()
                            model.readingProgressRevision &+= 1
                            model.toast.show("阅读进度已重置", systemImage: "arrow.counterclockwise")
                        }
                    }
                }
                .sheet(item: $downloadReport) { report in DownloadReportView(report: report) }
                .fileImporter(isPresented: $showImporter,
                              allowedContentTypes: importKind?.contentTypes ?? [.zip],
                              allowsMultipleSelection: importKind?.allowsMultipleSelection ?? false) { result in
                    handleImport(result)
                }
                .sheet(item: $exportRequest) { req in
                    CBZExportSheet(request: req)
                        .presentationDetents([.medium, .large])
                }
                .sheet(item: $sharedCBZ) { file in
                    CBZShareSheet(url: file.url) {
                        try? FileManager.default.removeItem(at: file.cleanupDirectory)
                        sharedCBZ = nil
                    }
                    .presentationDetents([.medium, .large])
                    .ignoresSafeArea()
                }
                .sensoryFeedback(.selection, trigger: selection)
                .sensoryFeedback(.impact(weight: .light), trigger: controlTick)
                .navigationDestination(isPresented: $showLabels) { DownloadLabelsView() }
                .withAppRoutes()
        }
        .navigate(appendingTo: $path)
        .popToRoot(for: .downloads, path: $path)
        .onChange(of: model.router.popToRootTick) { _, _ in
            guard model.router.popToRootTab == .downloads else { return }
            showLabels = false
        }
        .onChange(of: model.router.dismissSheetsTick) { _, _ in
            downloadReport = nil
            showImporter = false
            exportRequest = nil
            sharedCBZ = nil
        }
        .task {
            DownloadNotifier.shared.start(model)
            await archiveTasks.run(model)
        }
        .task(id: request) {
            guard let request else { searchResult = nil; return }
            do {
                try await Task.sleep(for: .milliseconds(80))
                let result = try await searchIndex.run(request, order: downloads.order, infos: downloads.infos,
                                                       tags: model.downloadTags.tagsByGid, sizes: sizes.sizes)
                guard !Task.isCancelled, request == searchRequest else { return }
                searchResult = (request, result)
            } catch is CancellationError { return }
            catch { model.toast.error(error) }
        }
        .task(id: sizeRequestKey) {
            guard sizeRequestKey != nil else { return }
            try? await Task.sleep(for: .milliseconds(150))
            if !Task.isCancelled { await sizes.refresh(model: model) }
        }
        // 读取下载画廊的标签，缺少的用 gdata 补齐（标签搜索用）
        .task(id: downloads.order.count) { model.downloadTags.refresh(model) }
        .onAppear {
            displayedQueueSummary = currentSummary
            queueToolbarAction = currentToolbarAction
            hasSyncedQueueUI = true
        }
        .onChange(of: currentSummary) { old, new in
            guard hasSyncedQueueUI else { return }
            if (old == nil) != (new == nil) {
                withAnimation(.smooth(duration: 0.28)) {
                    displayedQueueSummary = new
                }
            } else {
                displayedQueueSummary = new
            }
        }
        .onChange(of: currentToolbarAction) { _, new in
            guard hasSyncedQueueUI else { return }
            withAnimation(.smooth(duration: 0.25)) {
                queueToolbarAction = new
            }
        }
        .onChange(of: labelFilterRaw) { _, _ in exitEditing() }
    }

    private var isEditing: Bool { editMode.isEditing }

    private var navigationTitleText: String {
        if isEditing {
            return selection.isEmpty ? "选择项目" : "已选择 \(selection.count) 项"
        }
        return labelTitle(labelFilter)
    }

    // MARK: 筛选与排序

    private var labelFilter: DownloadLabelFilter {
        let f = DownloadLabelFilter(storageValue: labelFilterRaw)
        if case let .label(l) = f, !downloads.containLabel(l) { return .all }
        return f
    }

    private var sortOrder: DownloadSortOrder { DownloadSortOrder(rawValue: sortRaw) ?? .default }

    private var hasNonTextFilters: Bool {
        stateFilter != .all || categoryFilter != nil
    }

    private var isFiltered: Bool {
        hasNonTextFilters || !committedQuery.isEmpty
    }

    /// 生效的搜索词：编辑中为输入内容（实时筛选），否则为已提交的搜索词
    private var activeQuery: String {
        (search.isPresented ? search.text : committedQuery).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var searchRequest: DownloadSearch.Request? {
        let text = activeQuery
        guard !text.isEmpty || sortOrder != .default else { return nil }
        return .init(text: text, label: labelFilter, state: stateFilter, category: categoryFilter, sort: sortOrder,
                     japanese: model.setting(\.showJpnTitle), records: downloads.listRevision,
                     tags: text.isEmpty ? 0 : model.downloadTags.revision, sizes: sortOrder.needsFileSize ? sizes.revision : 0)
    }

    private var items: [DownloadInfo] {
        if let request = searchRequest {
            guard let result = searchResult, result.request.hasSameFilters(as: request) else { return [] }
            return result.gids.compactMap { downloads.downloadInfo($0) }
        }
        let label = labelFilter
        if label == .all && !hasNonTextFilters { return downloads.allInfoList }
        return downloads.allInfoList.filter {
            label.matches($0) && stateFilter.matches($0) && (categoryFilter == nil || $0.category == categoryFilter)
        }
    }

    private var canReorder: Bool {
        sortOrder == .default && stateFilter == .all && categoryFilter == nil && activeQuery.isEmpty
    }

    private func updateTagSuggestions(_ text: String) {
        suggestTask?.cancel()
        let keyword = TagSuggestionHelper.pendingKeyword(in: text)
        guard !keyword.isEmpty else {
            tagSuggestions = []
            return
        }
        let translation = model.setting(\.showTagTranslations) ? model.tagTranslation : nil
        let index = model.downloadTags
        suggestTask = Task {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let result = await index.suggestions(for: keyword, translation: translation)
            guard !Task.isCancelled else { return }
            tagSuggestions = result
        }
    }

    private var sizeRequestKey: Int? {
        guard (showSize || sortOrder.needsFileSize), !model.isMigratingDownloads else { return nil }
        return downloads.listRevision
    }

    private func labelTitle(_ f: DownloadLabelFilter) -> String {
        switch f {
        case .all: return "全部下载"
        case .defaultLabel: return "默认"
        case let .label(l): return l
        }
    }

    @ViewBuilder
    private var labelMenu: some View {
        Picker("标签", selection: Binding(get: { labelFilter.storageValue }, set: { labelFilterRaw = $0 })) {
            Label("全部（\(downloads.order.count)）", systemImage: "tray.full")
                .tag(DownloadLabelFilter.all.storageValue)
            Label("默认（\(downloads.labelCount(nil))）", systemImage: "tray")
                .tag(DownloadLabelFilter.defaultLabel.storageValue)
            ForEach(downloads.labelList.compactMap(\.label), id: \.self) { l in
                Label("\(l)（\(downloads.labelCount(l))）", systemImage: "tag")
                    .tag(DownloadLabelFilter.label(l).storageValue)
            }
        }
        Button {
            showLabels = true
        } label: {
            Label("管理标签", systemImage: "tag")
        }
    }

    // MARK: 内容

    @ViewBuilder
    private func content(_ list: [DownloadInfo], queueSummary: DownloadQueueSummarySnapshot?) -> some View {
        if let request = searchRequest, searchResult?.request.hasSameFilters(as: request) != true {
            ProgressView("正在筛选…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if list.isEmpty, archiveTasks.items.isEmpty {
            emptyView
        } else if model.setting(\.listMode) == .thumb {
            gridView(list, queueSummary: queueSummary)
        } else {
            listView(list, queueSummary: queueSummary)
        }
    }

    @ViewBuilder
    private var emptyView: some View {
        if downloads.order.isEmpty {
            ContentUnavailableView {
                Label("还没有下载", systemImage: "arrow.down.circle")
            } description: {
                Text("在画廊详情或长按菜单中下载画廊，也可以导入本地压缩包或文件夹。")
            } actions: {
                importMenu(label: Label("导入", systemImage: "square.and.arrow.down"))
                    .buttonStyle(.borderedProminent)
                    .disabled(isImporting)
            }
        } else if !activeQuery.isEmpty {
            ContentUnavailableView {
                Label("没有“\(activeQuery)”的结果", systemImage: "magnifyingglass")
            } description: {
                Text("可以按标题、上传者或标签搜索，标签写法与站点搜索相同，如 l:chinese$。")
            } actions: {
                if !committedQuery.isEmpty, !search.isPresented { Button("清除搜索") { committedQuery = "" } }
            }
        } else {
            ContentUnavailableView {
                Label("没有符合条件的下载", systemImage: "line.3.horizontal.decrease.circle")
            } actions: {
                if isFiltered { Button("清除筛选") { clearFilters() } }
            }
        }
    }

    private var selectionBinding: Binding<Set<Int64>> {
        Binding(get: { selection }, set: { if isEditing { selection = $0 } })
    }

    private func listView(_ list: [DownloadInfo], queueSummary: DownloadQueueSummarySnapshot?) -> some View {
        List(selection: selectionBinding) {
            queueSummaryRow(queueSummary)
            ArchiveTasksSection(tasks: archiveTasks)
            Section {
                privacyMigrationBanner
                filterHeader(list.count)
                if list.isEmpty {
                    emptyView
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 40)
                        .listRowSeparator(.hidden)
                        .selectionDisabled()
                } else {
                    ForEach(list) { info in
                        row(info)
                            .tag(info.gid)
                    }
                    .onMove(perform: moveAction)
                }
            } header: {
                if !archiveTasks.items.isEmpty, !list.isEmpty { Text("画廊") }
            }
        }
        .listStyle(.plain)
        .readableListWidth()
    }

    @ViewBuilder
    private func row(_ info: DownloadInfo) -> some View {
        DownloadItemRow(info: info, showsLabel: labelFilter == .all, showsSize: showSize,
                        fileSize: sizes.size(info.gid), isEditing: isEditing,
                        onOpen: { open(info) },
                        onOpenDetail: DownloadDisplay.isLocal(info) ? nil : { path.append(Route.gallery(info.galleryInfo)) },
                        onStart: { start([info.gid]) }, onStop: { stop([info.gid]) })
        .contextMenu { rowMenu(info) } preview: {
            GalleryContextPreview(info: DownloadDisplay.galleryInfo(for: info, model: model)).environment(model)
        }
        .swipeActions(edge: .leading) {
            if DownloadDisplay.canStart(info) {
                Button { start([info.gid]) } label: { Label("开始", systemImage: "play.fill") }
                    .tint(.green)
            } else if DownloadDisplay.canStop(info) {
                Button { stop([info.gid]) } label: { Label("暂停", systemImage: "pause.fill") }
                    .tint(.orange)
            }
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                pendingDelete = [info.gid]
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    private func gridView(_ list: [DownloadInfo], queueSummary: DownloadQueueSummarySnapshot?) -> some View {
        let minWidth = GalleryCellStyle.gridMinimumWidth(for: model.setting(\.thumbSize).rawValue)
        return ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if let summary = queueSummary {
                    DownloadQueueSummaryCard(summary: summary)
                        .padding(.top, 4)
                        .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
                }
                if !archiveTasks.items.isEmpty {
                    Label("归档下载", systemImage: "archivebox").font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(archiveTasks.items) { item in
                        ArchiveTaskRow(item: item, title: archiveTasks.title(item.gid), tasks: archiveTasks)
                        Divider()
                    }
                }
                privacyMigrationBanner
                filterHeader(list.count)
            }
            .padding(.horizontal, 16)
            if list.isEmpty {
                emptyView
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: minWidth), spacing: 10)], spacing: 14) {
                    ForEach(list) { info in
                        gridCell(info)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
            }
        }
    }

    @ViewBuilder
    private func gridCell(_ info: DownloadInfo) -> some View {
        let selected = selection.contains(info.gid)
        let cell = DownloadGridItem(info: info, isEditing: isEditing, isSelected: selected)
            .contentShape(Rectangle())
        if isEditing {
            Button { toggle(info.gid) } label: { cell }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
        } else {
            Button { open(info) } label: { cell }
                .buttonStyle(.plain)
                .contextMenu { rowMenu(info) } preview: {
                    GalleryContextPreview(info: DownloadDisplay.galleryInfo(for: info, model: model)).environment(model)
                }
        }
    }

    private var currentQueueSummary: DownloadQueueSummarySnapshot? {
        guard !isEditing else { return nil }
        return DownloadQueueSummarySnapshot.make(downloads: downloads, archiveTasks: archiveTasks)
    }

    private var currentQueueToolbarAction: QueueToolbarAction? {
        if !downloads.isIdle { return .pauseAll }
        if hasStartableDownloads { return .startAll }
        return nil
    }

    @ViewBuilder
    private func queueSummaryRow(_ summary: DownloadQueueSummarySnapshot?) -> some View {
        Section {
            if let summary {
                DownloadQueueSummaryCard(summary: summary)
                    .id("queue-summary-card")
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 2, trailing: 16))
                    .selectionDisabled()
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
            }
        }
    }

    private var hasStartableDownloads: Bool {
        downloads.allInfoList.contains(where: DownloadDisplay.canStart)
    }

    private func startAllDownloads() {
        DownloadNotifier.shared.requestAuthorizationIfNeeded()
        model.warnCellularIfNeeded()
        downloads.startAllDownload()
        controlTick += 1
    }

    private func pauseAllDownloads() {
        downloads.stopAllDownload()
        controlTick += 1
    }

    @ViewBuilder
    private var privacyMigrationBanner: some View {
        if model.shouldShowStoragePrivacyBanner {
            HStack(spacing: 10) {
                Image(systemName: "lock.shield")
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("下载文件当前在“文件”App 中可见")
                        .font(.footnote.weight(.medium))
                    Text("可一键移至私有存储并排除 iCloud 备份，随时可切回或导出 CBZ。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                if isMigratingPrivacy {
                    ProgressView()
                } else {
                    Button("隐藏") {
                        migrateToPrivateStorage()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    Button {
                        model.settings.hideStorageBannerDismissed = true
                        model.settingsDidChange()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 28, minHeight: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("关闭提示"))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 4, trailing: 16))
            .selectionDisabled()
        }
    }

    @ViewBuilder
    private func filterHeader(_ count: Int) -> some View {
        if isFiltered {
            VStack(alignment: .leading, spacing: 6) {
                if hasNonTextFilters {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            if stateFilter != .all {
                                FilterChip(title: stateFilter.title, systemImage: stateFilter.systemImage) {
                                    stateFilter = .all
                                }
                            }
                            if let c = categoryFilter {
                                FilterChip(title: EhCategory(rawValue: c).displayName, systemImage: "square.grid.3x3") {
                                    categoryFilter = nil
                                }
                            }
                        }
                    }
                }
                ResultSummaryBar(
                    text: "\(count) 项",
                    resetTitle: hasNonTextFilters ? "清除筛选" : "清除搜索",
                    onReset: clearFilters
                )
            }
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 2, trailing: 16))
            .selectionDisabled()
        }
    }

    private func clearFilters() {
        stateFilter = .all
        categoryFilter = nil
        committedQuery = ""
    }

    // MARK: 行菜单

    @ViewBuilder
    private func rowMenu(_ info: DownloadInfo) -> some View {
        let local = DownloadDisplay.isLocal(info)
        if !local || isReadable(info) {
            Button {
                commitActiveSearchIfNeeded()
                if local {
                    open(info)
                } else {
                    model.openReader(info.galleryInfo)
                }
            } label: { Label("阅读", systemImage: "book") }
        }
        if !local {
            Button {
                commitActiveSearchIfNeeded()
                path.append(Route.gallery(info.galleryInfo))
            } label: {
                Label("详情", systemImage: "info.circle")
            }
        }
        if DownloadDisplay.canStart(info) {
            Button { start([info.gid]) } label: { Label("开始", systemImage: "play") }
        } else if DownloadDisplay.canStop(info) {
            Button { stop([info.gid]) } label: { Label("暂停", systemImage: "pause") }
        } else if !local, info.state == DownloadInfo.stateFinish {
            Button {
                downloads.startRangeDownload([info.gid])
            } label: {
                Label("重新检查下载", systemImage: "arrow.clockwise")
            }
        }
        if !DownloadDisplay.canStop(info) {
            Button {
                Task {
                    let checks = await downloads.checkDownloadFiles([info.gid], archiveDirectory: model.activeArchiveDir)
                    downloadReport = DownloadReport(checks: checks)
                }
            } label: { Label("检查文件与重新关联", systemImage: "link") }
        }
        moveLabelMenu([info.gid])
        if DownloadCBZExportHelper.canExport(info, model: model) {
            Button {
                exportSingle(info)
            } label: {
                Label("导出为 CBZ", systemImage: "square.and.arrow.up")
            }
        }
        if !local, let url = BrowseGalleryActions.galleryURL(info.galleryInfo, site: model.site) {
            Divider()
            Button {
                UIPasteboard.general.string = url.absoluteString
                model.toast.show("链接已复制", systemImage: "doc.on.doc")
            } label: {
                Label("复制链接", systemImage: "link")
            }
            ShareLink(item: url, subject: Text(model.title(of: info.galleryInfo))) {
                Label("分享", systemImage: "square.and.arrow.up")
            }
        }
        Divider()
        Button(role: .destructive) {
            pendingDelete = [info.gid]
        } label: {
            Label("删除", systemImage: "trash")
        }
    }

    private func moveLabelMenu(_ gids: [Int64]) -> some View {
        Menu {
            Button {
                downloads.changeLabel(gids, to: nil)
                model.syncSidecarMetadata(for: gids)
                afterBatch()
            } label: {
                Label("默认", systemImage: "tray")
            }
            ForEach(downloads.labelList.compactMap(\.label), id: \.self) { l in
                Button {
                    downloads.changeLabel(gids, to: l)
                    model.syncSidecarMetadata(for: gids)
                    afterBatch()
                } label: {
                    Label(l, systemImage: "tag")
                }
            }
        } label: {
            Label("移动到标签", systemImage: "tag")
        }
    }

    // MARK: 工具栏

    @ToolbarContentBuilder
    private func toolbarContent(_ items: [DownloadInfo], queueAction: QueueToolbarAction?) -> some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            if isEditing {
                let visible = items
                let allSelected = !visible.isEmpty && visible.allSatisfy { selection.contains($0.gid) }
                Button(allSelected ? "取消全选" : "全选") {
                    selection = allSelected ? [] : Set(visible.map(\.gid))
                }
                .disabled(visible.isEmpty)
            } else if !items.isEmpty {
                Button("选择") {
                    withAnimation { editMode = .active }
                }
            }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            if isEditing {
                Button("完成") {
                    withAnimation { exitEditing() }
                }
                .fontWeight(.semibold)
            } else {
                if isImporting || isPreparingShare {
                    ProgressView()
                        .accessibilityLabel(Text(isImporting ? "正在导入" : "正在打包 CBZ"))
                        .transition(.opacity)
                } else if let action = queueAction {
                    Button {
                        switch action {
                        case .pauseAll: pauseAllDownloads()
                        case .startAll: startAllDownloads()
                        }
                    } label: {
                        Label(
                            action == .pauseAll ? "全部暂停" : "全部开始",
                            systemImage: action == .pauseAll ? "pause" : "play"
                        )
                        .contentTransition(.symbolEffect(.replace))
                        .animation(.smooth(duration: 0.25), value: action)
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.85)))
                }
                moreMenu(items)
                ListSearchButton { search.present() }
                    .disabled(downloads.order.isEmpty)
            }
        }
        if isEditing {
            ToolbarItemGroup(placement: .bottomBar) {
                let visible = items
                let selectedInfos = visible.filter { selection.contains($0.gid) }
                let selected = selectedInfos.map(\.gid)
                let canStartAny = selectedInfos.contains(where: DownloadDisplay.canStart)
                let canStopAny = selectedInfos.contains(where: DownloadDisplay.canStop)
                let canExportAny = selectedInfos.contains { DownloadCBZExportHelper.canExport($0, model: model) }
                Button {
                    start(selected)
                    exitEditing()
                } label: {
                    Label("开始", systemImage: "play")
                }
                .disabled(!canStartAny)
                Spacer()
                Button {
                    stop(selected)
                    exitEditing()
                } label: {
                    Label("暂停", systemImage: "pause")
                }
                .disabled(!canStopAny)
                Spacer()
                moveLabelMenu(selected)
                    .disabled(selected.isEmpty)
                Spacer()
                Button {
                    beginBatchExport(selectedInfos)
                    exitEditing()
                } label: {
                    Label("导出", systemImage: "square.and.arrow.up")
                }
                .disabled(!canExportAny)
                Spacer()
                Button(role: .destructive) {
                    pendingDelete = selected
                } label: {
                    Label("删除", systemImage: "trash")
                }
                .disabled(selected.isEmpty)
            }
        }
    }

    private func importMenu(label: Label<Text, Image>) -> some View {
        Menu {
            Button {
                beginImport(.archive)
            } label: {
                Label("导入压缩包（zip / cbz）", systemImage: "doc.zipper")
            }
            Button {
                beginImport(.folder)
            } label: {
                Label("导入文件夹（相册 / CBZ 目录）", systemImage: "folder")
            }
            Button {
                beginImport(.downloadRoot)
            } label: {
                Label("导入 Android 下载目录", systemImage: "externaldrive")
            }
        } label: {
            label
        }
    }

    private func moreMenu(_ items: [DownloadInfo]) -> some View {
        Menu {
            Section {
                Button {
                    startAllDownloads()
                } label: {
                    Label("全部开始", systemImage: "play")
                }
                .disabled(!hasStartableDownloads)
                Button {
                    pauseAllDownloads()
                } label: {
                    Label("全部暂停", systemImage: "pause")
                }
                .disabled(downloads.isIdle)
            }
            Section {
                Picker(selection: $stateFilter) {
                    ForEach(DownloadStateFilter.allCases, id: \.self) { s in
                        Label(s.title, systemImage: s.systemImage).tag(s)
                    }
                } label: {
                    Label("状态", systemImage: "line.3.horizontal.decrease.circle")
                }
                .pickerStyle(.menu)
                Picker(selection: $categoryFilter) {
                    Text("全部分类").tag(Int?.none)
                    ForEach(EhCategory.ordered + [EhCategory.unknown], id: \.rawValue) { c in
                        Text(c.displayName).tag(Int?.some(c.rawValue))
                    }
                } label: {
                    Label("分类", systemImage: "square.grid.3x3")
                }
                .pickerStyle(.menu)
                Picker(selection: $sortRaw) {
                    ForEach(DownloadSortOrder.allCases, id: \.self) { s in
                        Text(s.title).tag(s.rawValue)
                    }
                } label: {
                    Label("排序", systemImage: "arrow.up.arrow.down")
                }
                .pickerStyle(.menu)
            }
            Section {
                Picker("布局", selection: model.binding(\.listMode)) {
                    Label("列表", systemImage: "list.bullet").tag(EhSettings.ListMode.detail)
                    Label("网格", systemImage: "square.grid.2x2").tag(EhSettings.ListMode.thumb)
                }
                if model.setting(\.listMode) == .detail {
                    Toggle(isOn: $showSize) {
                        Label("显示页数与大小", systemImage: "internaldrive")
                    }
                }
            }
            Section {
                importMenu(label: Label("导入", systemImage: "square.and.arrow.down"))
                    .disabled(isImporting)
                Button {
                    beginBatchExport(items)
                } label: {
                    Label("导出当前列表为 CBZ", systemImage: "square.and.arrow.up")
                }
                .disabled(!items.contains { DownloadCBZExportHelper.canExport($0, model: model) })
                Button {
                    confirmResetProgress = true
                } label: {
                    Label("重置阅读进度", systemImage: "arrow.counterclockwise")
                }
                .disabled(downloads.order.isEmpty)
            }
        } label: {
            Label("更多", systemImage: MoreMenuIcon.systemName)
        }
    }

    // MARK: 操作

    private func isReadable(_ info: DownloadInfo) -> Bool {
        DownloadDisplay.isLocal(info) || info.state == DownloadInfo.stateFinish
            || info.state == DownloadInfo.stateDownload || info.finished > 0
            || downloads.currentGid == info.gid
    }

    private func commitActiveSearchIfNeeded() {
        guard search.isPresented else { return }
        committedQuery = search.text.trimmingCharacters(in: .whitespacesAndNewlines)
        search.isPresented = false
    }

    /// 点击行：已完成 / 下载中 / 已有已下载页 / 本地导入 → 阅读器；其余 → 详情（点击封面始终进入详情）
    private func open(_ info: DownloadInfo) {
        commitActiveSearchIfNeeded()
        if isReadable(info) {
            model.resumeReading(info.galleryInfo)
        } else {
            path.append(Route.gallery(info.galleryInfo))
        }
    }

    /// 按当前显示顺序排列的选中项
    private var orderedSelection: [Int64] {
        items.map(\.gid).filter { selection.contains($0) }
    }

    private func start(_ gids: [Int64]) {
        controlTick += 1
        DownloadNotifier.shared.requestAuthorizationIfNeeded()
        model.warnCellularIfNeeded()
        let ordered = downloads.order.filter { gids.contains($0) }
        if ordered.count == 1, let gid = ordered.first, let info = downloads.downloadInfo(gid) {
            downloads.startDownload(info.galleryInfo, label: info.label)
        } else {
            downloads.startRangeDownload(ordered)
        }
    }

    private func stop(_ gids: [Int64]) {
        controlTick += 1
        if gids.count == 1, let gid = gids.first {
            downloads.stopDownload(gid)
        } else {
            downloads.stopRangeDownload(gids)
        }
    }

    private var deleteDialogBinding: Binding<Bool> {
        Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })
    }

    private var deleteTitle: String {
        guard let gids = pendingDelete else { return "删除下载" }
        if gids.count == 1 { return "删除此下载？" }
        return "删除选中的 \(gids.count) 项下载？"
    }

    private var deleteMessage: String {
        if let gids = pendingDelete, gids.count == 1, let info = downloads.downloadInfo(gids[0]) {
            return "“\(model.title(of: info.galleryInfo))”\n删除文件会同时移除已下载的图片，无法恢复。"
        }
        return "删除文件会同时移除已下载的图片，无法恢复。"
    }

    private func performDelete(deleteFiles: Bool) {
        guard let gids = pendingDelete else { return }
        pendingDelete = nil
        DownloadImporter.delete(gids, deleteFiles: deleteFiles, model: model)
        for gid in gids { sizes.invalidate(gid) }
        Haptics.success()
        if isEditing { exitEditing() }
    }

    private var moveAction: ((IndexSet, Int) -> Void)? {
        guard canReorder, isEditing else { return nil }
        return { move($0, $1) }
    }

    private func move(_ source: IndexSet, _ destination: Int) {
        guard let from = source.first else { return }
        let to = destination > from ? destination - 1 : destination
        switch labelFilter {
        case .all: downloads.moveDownload(label: nil, allLabels: true, from: from, to: to)
        case .defaultLabel: downloads.moveDownload(label: nil, from: from, to: to)
        case let .label(l): downloads.moveDownload(label: l, from: from, to: to)
        }
    }

    private func toggle(_ gid: Int64) {
        if selection.contains(gid) { selection.remove(gid) } else { selection.insert(gid) }
    }

    private func exitEditing() {
        editMode = .inactive
        selection = []
    }

    private func afterBatch() {
        if isEditing { exitEditing() }
    }

    // MARK: 导入

    private func beginImport(_ kind: DownloadImportKind) {
        guard !isImporting else { return }
        importKind = kind
        showImporter = true
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        guard let kind = importKind else { return }
        switch result {
        case let .success(urls):
            guard !urls.isEmpty else { return }
            isImporting = true
            let label = labelFilter.labelValue
            Task {
                let checks = await DownloadImporter.run(kind, urls: urls, label: label, model: model)
                isImporting = false
                if checks.count == 1, let single = checks.first, single.outcome == .added || single.outcome == .existing {
                    model.toast.show(single.outcome == .added ? "已导入 1 项" : "此项已存在", systemImage: "square.and.arrow.down")
                } else {
                    downloadReport = DownloadReport(checks: checks)
                }
            }
        case let .failure(error):
            model.toast.error(error)
        }
    }

    // MARK: 导出与隐私迁移

    private func exportSingle(_ info: DownloadInfo) {
        guard !isPreparingShare else { return }
        isPreparingShare = true
        Task {
            defer { isPreparingShare = false }
            do {
                sharedCBZ = try await DownloadCBZExportHelper.prepareSingleShare(info, model: model)
            } catch {
                model.toast.error(error)
            }
        }
    }

    private func beginBatchExport(_ list: [DownloadInfo]) {
        let req = DownloadCBZExportHelper.makeRequest(from: list, model: model)
        guard !req.infos.isEmpty else {
            model.toast.show("没有可导出的已完成画廊", systemImage: "exclamationmark.circle")
            return
        }
        exportRequest = req
    }

    private func migrateToPrivateStorage() {
        guard !isMigratingPrivacy else { return }
        isMigratingPrivacy = true
        Task {
            defer { isMigratingPrivacy = false }
            if model.setting(\.enableFingerprint) {
                let auth = await AppLockModel.evaluate(reason: "将下载内容移至私有存储")
                if case let .failure(msg) = auth {
                    if let msg { model.toast.show(msg, systemImage: "exclamationmark.circle") }
                    return
                }
            }
            do {
                _ = try await model.setDownloadFilesHidden(true)
                Haptics.success()
                model.toast.show("已移至私有存储，可在“设置 › 下载”中随时切回", systemImage: "lock.shield")
            } catch {
                model.toast.error(error)
            }
        }
    }
}
