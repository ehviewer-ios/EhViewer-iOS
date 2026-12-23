import SwiftUI
import EhCore
import EhStorage
import EhSpider

/// 历史标签页。对应 Android `HistoryScene`：
/// 列表（`observeHistory`，按时间降序，今天 / 昨天 / 更早 分组并显示浏览时间与阅读进度）、
/// 点击行继续阅读、点击封面进入详情（与下载页一致）、左滑删除、清空（确认）、长按菜单（复用 `GalleryContextMenu`）、搜索。
struct HistoryTab: View {
    @Environment(AppModel.self) private var model
    @State private var path = NavigationPath()
    @State private var history: [HistoryInfo] = []
    @State private var localFavGids: Set<Int64> = []
    @State private var favOverrides: [Int64: (slot: Int, name: String?)] = [:]
    @State private var loaded = false
    @State private var loadError: Error?
    @State private var search = SubmittedSearchState()
    @State private var committedQuery = ""
    @State private var confirmClearScope: ClearScope?
    @State private var clearedTick = 0
    /// 用于跨天时刷新分组
    @State private var today = Calendar.current.startOfDay(for: Date())

    private enum ClearScope { case today, all }

    var body: some View {
        let matches = filtered
        NavigationStack(path: $path) {
            content(matches)
                .navigationTitle("历史")
                .navigationBarTitleDisplayMode(.inline)
                .submittedSearch(
                    search,
                    committed: { committedQuery },
                    prompt: "搜索历史",
                    resultText: "\(matches.count) 条结果",
                    onSubmit: { committedQuery = $0.trimmingCharacters(in: .whitespacesAndNewlines) },
                    onClear: { committedQuery = "" }
                )
                .toolbar {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Menu {
                            Button(role: .destructive) {
                                confirmClearScope = .today
                            } label: {
                                Label("清除今天的历史", systemImage: "clock.badge.xmark")
                            }
                            .disabled(todayItems.isEmpty)
                            Button(role: .destructive) {
                                confirmClearScope = .all
                            } label: {
                                Label("清空全部历史", systemImage: "trash")
                            }
                            .disabled(history.isEmpty)
                        } label: {
                            Label("更多", systemImage: MoreMenuIcon.systemName)
                        }
                        .disabled(history.isEmpty)
                        ListSearchButton { search.present() }
                            .disabled(history.isEmpty)
                    }
                }
                .sensoryFeedback(.success, trigger: clearedTick)
                .confirmationDialog(
                    clearDialogTitle,
                    isPresented: Binding(get: { confirmClearScope != nil }, set: { if !$0 { confirmClearScope = nil } }),
                    titleVisibility: .visible
                ) {
                    if let scope = confirmClearScope {
                        Button(scope == .today ? "清除今天" : "清空全部", role: .destructive) {
                            clear(scope)
                        }
                    }
                } message: {
                    Text("此操作无法撤销。")
                }
                .withAppRoutes()
        }
        .navigate(appendingTo: $path)
        .popToRoot(for: .history, path: $path)
        .task { await observe() }
        .task { await observeLocalFavorites() }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            today = Calendar.current.startOfDay(for: Date())
        }
    }

    // MARK: 数据

    private func observe() async {
        do {
            for try await list in model.database.observeHistory() {
                history = list
                loaded = true
                loadError = nil
            }
        } catch {
            guard !(error is CancellationError) else { return }
            loadError = error
            loaded = true
        }
    }

    private func observeLocalFavorites() async {
        do {
            for try await list in model.database.observeLocalFavorites() {
                localFavGids = Set(list.map(\.gid))
            }
        } catch {
            // 取消或读取失败时忽略，不影响历史列表
        }
    }

    private var activeQuery: String {
        (search.isPresented ? search.text : committedQuery).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var todayItems: [HistoryInfo] {
        history.filter { bucket($0) == .today }
    }

    private var clearDialogTitle: String {
        switch confirmClearScope {
        case .today: return "清除今天 \(todayItems.count) 条浏览历史？"
        case .all: return "清空全部 \(history.count) 条浏览历史？"
        case nil: return ""
        }
    }

    private var filtered: [HistoryInfo] {
        let q = activeQuery
        guard !q.isEmpty else { return history }
        return history.filter { h in
            [h.title, h.titleJpn, h.uploader].contains { $0?.localizedCaseInsensitiveContains(q) ?? false }
        }
    }

    private enum Bucket: Int, CaseIterable {
        case today, yesterday, earlier
        var title: String {
            switch self {
            case .today: return "今天"
            case .yesterday: return "昨天"
            case .earlier: return "更早"
            }
        }
    }

    private func bucket(_ h: HistoryInfo) -> Bucket {
        let d = Date(timeIntervalSince1970: TimeInterval(h.time) / 1000)
        if d >= today { return .today }
        if let y = Calendar.current.date(byAdding: .day, value: -1, to: today), d >= y { return .yesterday }
        return .earlier
    }

    private func groups(_ matches: [HistoryInfo]) -> [(Bucket, [HistoryInfo])] {
        let dict = Dictionary(grouping: matches, by: bucket)
        return Bucket.allCases.compactMap { b in dict[b].map { (b, $0) } }
    }

    // MARK: 内容

    @ViewBuilder
    private func content(_ matches: [HistoryInfo]) -> some View {
        if !loaded {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let loadError, history.isEmpty {
            ErrorStateView(error: loadError) {
                self.loadError = nil
                loaded = false
                Task { await observe() }
            }
        } else if history.isEmpty {
            EmptyStateView(title: "没有浏览历史", systemImage: "clock", message: "打开过的画廊会显示在这里。")
        } else if matches.isEmpty {
            ContentUnavailableView {
                Label("没有“\(activeQuery)”的历史记录", systemImage: "magnifyingglass")
            } actions: {
                if !committedQuery.isEmpty, !search.isPresented {
                    Button("清除搜索") { committedQuery = "" }
                }
            }
        } else {
            List {
                if !committedQuery.isEmpty, !search.isPresented {
                    ResultSummaryBar(text: "\(matches.count) 条结果", resetTitle: "清除搜索") {
                        committedQuery = ""
                    }
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16))
                }
                ForEach(groups(matches), id: \.0) { bucket, items in
                    Section(bucket.title) {
                        ForEach(items) { h in
                            row(h, bucket: bucket)
                        }
                    }
                }
            }
            .listStyle(.plain)
            .readableListWidth()
        }
    }

    private func row(_ h: HistoryInfo, bucket: Bucket) -> some View {
        var info = h.galleryInfo
        if let override = favOverrides[info.gid] {
            info.favoriteSlot = override.slot
            info.favoriteName = override.name
        } else if localFavGids.contains(info.gid) {
            info.favoriteSlot = -1
            info.favoriteName = "本地收藏"
        }
        if info.rating < 0 { info.rating = 0 }
        if info.pages == 0, model.downloadState(gid: info.gid) != nil,
           let dl = model.downloads.structuralInfo(info.gid), dl.token == info.token, dl.total > 0 {
            info.pages = dl.total
        }
        let local = info.token.isEmpty || info.token == DownloadManager.localToken
        let openDetailAction: (() -> Void)? = local ? nil : { openDetail(info) }
        return HistoryEntry(info: info, time: timeText(h, bucket: bucket),
                            onOpen: { open(info) }, onOpenDetail: openDetailAction)
            .contextMenu {
                if !local {
                    GalleryContextMenu(info: info, onRead: { open(info) }, onOpenDetail: openDetailAction,
                                       onFavoriteChanged: { slot, name in
                        if slot >= 0 {
                            favOverrides[info.gid] = (slot, name)
                        } else {
                            favOverrides.removeValue(forKey: info.gid)
                        }
                    })
                } else {
                    Button { open(info) } label: {
                        Label("阅读", systemImage: "book")
                    }
                }
                Section {
                    Button(role: .destructive) {
                        delete(h)
                    } label: {
                        Label("删除记录", systemImage: "trash")
                    }
                }
            } preview: {
                GalleryContextPreview(info: info).environment(model)
            }
            .swipeActions(edge: .trailing) {
                Button(role: .destructive) {
                    delete(h)
                } label: {
                    Label("删除", systemImage: "trash")
                }
            }
            .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 6, trailing: 16))
            .alignmentGuide(.listRowSeparatorLeading) { d in d[.leading] }
    }

    private func timeText(_ h: HistoryInfo, bucket: Bucket) -> String {
        let d = Date(timeIntervalSince1970: TimeInterval(h.time) / 1000)
        switch bucket {
        case .today, .yesterday:
            return d.formatted(date: .omitted, time: .shortened)
        case .earlier:
            return d.formatted(date: .abbreviated, time: .shortened)
        }
    }

    // MARK: 操作

    private func commitActiveSearchIfNeeded() {
        guard search.isPresented else { return }
        committedQuery = search.text.trimmingCharacters(in: .whitespacesAndNewlines)
        search.isPresented = false
    }

    /// 点击行直接继续阅读（与下载页对齐）
    private func open(_ info: GalleryInfo) {
        commitActiveSearchIfNeeded()
        model.resumeReading(info)
    }

    /// 点击封面或菜单“详情”进入画廊详情
    private func openDetail(_ info: GalleryInfo) {
        commitActiveSearchIfNeeded()
        path.append(Route.gallery(info))
    }

    private func delete(_ h: HistoryInfo) {
        do {
            try model.database.deleteHistoryInfo(h)
            Haptics.success()
        } catch {
            model.toast.error(error)
        }
    }

    private func clear(_ scope: ClearScope) {
        do {
            switch scope {
            case .today:
                for h in todayItems {
                    try model.database.deleteHistoryInfo(h)
                }
            case .all:
                try model.database.clearHistoryInfo()
            }
            clearedTick += 1
        } catch {
            model.toast.error(error)
        }
    }
}

/// 历史列表行：复用 `GalleryRow`，下方独立一行显示浏览时间、阅读进度与下载状态。
/// 点击行直接继续阅读，点击封面进入详情（与下载页对齐），进度只为可见行加载。
private struct HistoryEntry: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let info: GalleryInfo
    let time: String
    var onOpen: () -> Void
    var onOpenDetail: (() -> Void)?
    @State private var page: Int?

    private var thumbWidth: CGFloat { model.setting(\.detailSize) == .short ? 64 : 84 }

    var body: some View {
        let showProgress = model.setting(\.showReadProgress)
        let progressKey: Int? = showProgress ? model.readingProgressRevision : nil
        ZStack(alignment: .topLeading) {
            Button(action: onOpen) {
                VStack(alignment: .leading, spacing: 4) {
                    GalleryRow(info: info, thumbWidth: thumbWidth)
                    footer(showProgress: showProgress)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("history-item")
            .accessibilityActions {
                if let onOpenDetail { Button("查看详情", action: onOpenDetail) }
            }
            if let onOpenDetail {
                GalleryCoverDetailButton(thumbWidth: thumbWidth, action: onOpenDetail)
            }
        }
        .task(id: progressKey) {
            guard showProgress else {
                page = nil
                return
            }
            let progress = await model.readProgress(gid: info.gid, token: info.token)
            if !Task.isCancelled { page = progress }
        }
    }

    private func footer(showProgress: Bool) -> some View {
        let pageText = (showProgress ? page : nil).map { "读到第 \($0 + 1) 页" }
        return HStack(spacing: 6) {
            if let pageText {
                Group {
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 2) {
                            timeLabel
                            Text(pageText)
                        }
                    } else {
                        HStack(spacing: 4) {
                            timeLabel
                            Text("·").accessibilityHidden(true)
                            Text(pageText)
                        }
                    }
                }
                .font(.caption.monospacedDigit())
                .lineLimit(1)
            } else {
                timeLabel
                    .font(.caption.monospacedDigit())
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            GalleryDownloadBadgeSlot(gid: info.gid, alignedTrailing: false)
        }
        .foregroundStyle(.secondary)
    }

    private var timeLabel: some View {
        HStack(spacing: 3) {
            Image(systemName: "clock")
                .accessibilityHidden(true)
            Text(time)
        }
    }
}
