import SwiftUI
import EhCore
import EhStorage
import EhSpider

/// 历史标签页。对应 Android `HistoryScene`：
/// 列表（`observeHistory`，按时间降序，今天 / 昨天 / 更早 分组并显示浏览时间）、点击进入详情、
/// 左滑删除、清空（确认）、长按菜单（复用 `GalleryContextMenu`）、搜索。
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
        return HistoryEntry(info: info, time: timeText(h, bucket: bucket))
        .contextMenu {
            if !info.token.isEmpty, info.token != DownloadManager.localToken {
                GalleryContextMenu(info: info, onFavoriteChanged: { slot, name in
                    if slot >= 0 {
                        favOverrides[info.gid] = (slot, name)
                    } else {
                        favOverrides.removeValue(forKey: info.gid)
                    }
                })
            }
            Section {
                Button(role: .destructive) {
                    delete(h)
                } label: {
                    Label("删除记录", systemImage: "trash")
                }
            }
        } preview: {
            if !info.token.isEmpty, info.token != DownloadManager.localToken {
                GalleryContextPreview(info: info).environment(model)
            }
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                delete(h)
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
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

/// 对应 Android HistoryScene。独立按钮避免阅读与详情同时触发，进度只为可见行加载。
private struct HistoryEntry: View {
    @Environment(AppModel.self) private var model
    @Environment(\.navigate) private var navigate
    let info: GalleryInfo
    let time: String
    @State private var page: Int?

    var body: some View {
        let local = info.token.isEmpty || info.token == DownloadManager.localToken
        let showProgress = model.setting(\.showReadProgress)
        VStack(alignment: .leading, spacing: 0) {
            Button {
                if local { model.resumeReading(info) }
                else { navigate(.gallery(info)) }
            } label: {
                GalleryRow(info: info, thumbWidth: model.setting(\.detailSize) == .short ? 64 : 84) {
                    HStack(spacing: 6) {
                        Label(time, systemImage: "clock").font(.caption2.monospacedDigit())
                        Spacer()
                        if let state = model.downloadState(gid: info.gid) { GalleryDownloadBadge(state: state) }
                    }
                    .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button { model.resumeReading(info) } label: {
                HStack {
                    if showProgress, let page {
                        Text("上次读到第 \(page + 1) 页").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Label(page == nil ? "阅读" : "继续阅读", systemImage: "book").font(.subheadline.weight(.medium))
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("history-read-\(info.gid)")
        }
        .task(id: model.readingProgressRevision) {
            let progress = await model.readProgress(gid: info.gid, token: info.token)
            if !Task.isCancelled { page = progress }
        }
    }
}
