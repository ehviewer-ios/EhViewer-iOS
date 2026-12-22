import SwiftUI
import EhCore
import EhStorage

/// 画廊列表（首页 / 订阅 / 热门 / 搜索 / 上传者 / 标签 / 以图搜图 / 排行榜完整榜单）。
/// 对应 Android `GalleryListScene`：搜索（带标签翻译建议与历史）、搜索范围、分类与高级搜索、以图搜图、
/// 快速搜索、跳页（页码 / 日期 seek）、列表/网格两种布局、长按菜单。
struct GalleryListView: View {
    let builder: ListUrlBuilder
    var title: String?

    @Environment(AppModel.self) private var model
    @Environment(\.navigate) private var navigate
    @State private var vm: GalleryListModel

    /// 搜索框。未在编辑时显示当前条件对应的搜索词（标签、上传者页为站点搜索语法），点按即可在此基础上修改；
    /// 滚动后搜索框收起，可用导航栏的搜索按钮打开
    @State private var search = SubmittedSearchState()

    @State private var scope: BrowseSearchScope = .keyword
    @State private var tagSuggestions: [TagSuggestion] = []
    @State private var suggestTask: Task<Void, Never>?

    @State private var sheet: SheetKind?

    private enum SheetKind: String, Identifiable {
        case filter, imageSearch, quickSearch, jump
        var id: String { rawValue }
    }

    init(builder: ListUrlBuilder, title: String? = nil) {
        self.builder = builder
        self.title = title
        _vm = State(initialValue: GalleryListModel(builder: builder))
    }

    init(viewModel: GalleryListModel, title: String? = nil) {
        self.builder = viewModel.base
        self.title = title
        _vm = State(initialValue: viewModel)
    }

    var body: some View {
        content
            .overlay {
                if search.isPresented, BrowseSearchSuggestions.hasContent(text: search.text, tagSuggestions: tagSuggestions) {
                    BrowseSearchSuggestions(text: search.text, scope: scope, tagSuggestions: tagSuggestions,
                                            onOpenLink: { handleSuggestedLink($0) },
                                            onSearch: { searchHistory($0) },
                                            onFillText: { search.text = $0 })
                }
            }
            .navigationTitle(navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .submittedSearch(search, committed: { vm.searchBarText },
                             prompt: searchPrompt,
                             resultText: resultText,
                             onSubmit: { performSearch($0) },
                             onClear: { vm.clearKeywordOnly() },
                             onEdit: { updateTagSuggestions($0) },
                             onEndEditing: {
                                 suggestTask?.cancel()
                                 tagSuggestions = []
                             },
                             // 搜索范围回到“关键词”，便于在搜索词后面追加条件
                             onSync: { if scope != .keyword { scope = .keyword } })
            // 只在编辑时显示搜索范围（搜索框里有文字时系统默认也会显示）
            .searchScopes($scope, activation: .onSearchPresentation) {
                ForEach(BrowseSearchScope.allCases, id: \.self) { s in
                    Text(s.title).tag(s)
                }
            }
            .toolbar { toolbarContent }
            .sheet(item: $sheet) { kind in sheetView(kind) }
            .task(id: model.accountSession) { vm.start(model) }
            .onChange(of: scope) { _, newScope in
                if search.isPresented {
                    let cleaned = GalleryListModel.sanitizedText(search.text, for: newScope)
                    if cleaned != search.text { search.text = cleaned }
                    updateTagSuggestions(search.text)
                }
            }
            .onChange(of: model.site) { _, _ in
                vm.apply(vm.builder)
            }
            .onChange(of: model.router.dismissSheetsTick) { _, _ in
                sheet = nil
            }
    }

    private var searchPrompt: String {
        switch scope {
        case .uploader: return "搜索上传者"
        case .tag: return "搜索标签（如 female:…）"
        case .keyword:
            if vm.builder.mode == .subscription { return "搜索订阅" }
            return model.site == .ex ? "搜索 ExHentai" : "搜索 E-Hentai"
        }
    }

    // MARK: 内容

    @ViewBuilder
    private var content: some View {
        if vm.items.isEmpty {
            switch vm.phase {
            case .idle, .loading:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed:
                ScrollView {
                    VStack {
                        headerBar
                        ErrorStateView(error: vm.lastError ?? EhError.other("未知错误")) {
                            Task { await vm.refresh() }
                        }
                        .padding(.top, 60)
                    }
                }
                .refreshable { await vm.refresh() }
            case .loaded:
                ScrollView {
                    VStack {
                        headerBar
                        if vm.footer == .loading {
                            ProgressView().padding(.top, 60)
                        } else if case let .failed(msg) = vm.footer {
                            ErrorStateView(error: EhError.other(msg)) {
                                vm.retryLoadMore()
                            }
                            .padding(.top, 60)
                        } else {
                            emptyResultView
                                .padding(.top, 60)
                        }
                    }
                }
                .refreshable { await vm.refresh() }
            }
        } else if model.setting(\.listMode) == .thumb {
            gridView
        } else {
            listView
        }
    }

    /// 无结果：有关键词时按系统搜索无结果样式显示，条件被修改过时提供“重置条件”
    @ViewBuilder
    private var emptyResultView: some View {
        let keyword = vm.builder.keyword ?? ""
        let isSearch = vm.isModified && !keyword.isEmpty
            && (vm.builder.mode == .normal || vm.builder.mode == .subscription)
        ContentUnavailableView {
            if vm.hasMore {
                Label("本页画廊已被过滤器隐藏", systemImage: "line.3.horizontal.decrease.circle")
            } else if isSearch {
                Label("没有“\(keyword)”的结果", systemImage: "magnifyingglass")
            } else {
                Label(vm.emptyMessage, systemImage: "magnifyingglass")
            }
        } description: {
            if vm.hasMore {
                Text("还有后续页面可继续加载，也可以调整筛选条件。")
            } else if isSearch {
                Text("请检查拼写，或调整筛选条件后重试。")
            }
        } actions: {
            if vm.hasMore {
                Button("继续加载") { vm.loadMore() }
                    .buttonStyle(.borderedProminent)
            }
            if vm.isModified {
                if vm.hasMore {
                    Button("重置条件") { resetConditions() }
                        .buttonStyle(.bordered)
                } else {
                    Button("重置条件") { resetConditions() }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private func resetConditions() {
        vm.reset()
    }

    private var listView: some View {
        List {
            if showsHeader {
                headerBar
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                    .listRowSeparator(.hidden)
            }
            previousButton
            ForEach(Array(vm.items.enumerated()), id: \.element.gid) { index, info in
                NavigationLink(value: Route.gallery(info, origin: vm.listID)) {
                    GalleryRow(info: info, thumbWidth: model.setting(\.detailSize) == .short ? 64 : 84) {
                        if let state = model.downloadState(gid: info.gid) {
                            HStack { Spacer(); GalleryDownloadBadge(state: state) }
                        }
                    }
                }
                .accessibilityIdentifier("gallery-item")
                .contextMenu {
                    contextMenu(info)
                } preview: {
                    GalleryContextPreview(info: info).environment(model)
                }
                .onAppear { itemAppeared(index) }
            }
            LoadMoreFooter(state: vm.footer, onAppear: { vm.loadMore() }, retry: { vm.retryLoadMore() })
        }
        .listStyle(.plain)
        .readableListWidth()
        .refreshable { await vm.refresh() }
        .accessibilityIdentifier("gallery-list")
    }

    private var gridView: some View {
        ScrollView {
            if showsHeader {
                headerBar.padding(.horizontal, 16).padding(.top, 4)
            }
            previousButton
            let minWidth = GalleryCellStyle.gridMinimumWidth(for: model.setting(\.thumbSize).rawValue)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: minWidth), spacing: 10)], spacing: 14) {
                ForEach(Array(vm.items.enumerated()), id: \.element.gid) { index, info in
                    NavigationLink(value: Route.gallery(info, origin: vm.listID)) {
                        GalleryGridCell(info: info, downloadState: model.downloadState(gid: info.gid))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("gallery-item")
                    .contextMenu {
                        contextMenu(info)
                    } preview: {
                        GalleryContextPreview(info: info).environment(model)
                    }
                    .onAppear { itemAppeared(index) }
                }
            }
            .padding(.horizontal, 12)
            LoadMoreFooter(state: vm.footer, onAppear: { vm.loadMore() }, retry: { vm.retryLoadMore() })
        }
        .refreshable { await vm.refresh() }
        .accessibilityIdentifier("gallery-list")
    }

    @ViewBuilder
    private var previousButton: some View {
        if vm.canLoadPrevious {
            HStack {
                Spacer()
                if vm.isLoadingPrevious {
                    ProgressView()
                        .frame(minHeight: 44)
                } else {
                    Button {
                        vm.loadPrevious()
                    } label: {
                        Label("加载上一页", systemImage: "arrow.up.circle")
                            .font(.footnote)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                }
                Spacer()
            }
            .listRowSeparator(.hidden)
        }
    }

    private func contextMenu(_ info: GalleryInfo) -> some View {
        GalleryContextMenu(info: info, onFavoriteChanged: { slot, name in
            vm.updateFavorite(gid: info.gid, slot: slot, name: name)
        })
    }

    private func itemAppeared(_ index: Int) {
        if index >= vm.items.count - 6 { vm.loadMore() }
    }

    // MARK: 顶部筛选芯片与轻量结果摘要（不再重复抄写顶部搜索栏的关键词）

    private var categoryCount: Int? {
        let b = vm.builder
        guard b.category != EhUtils.NONE, b.category & EhUtils.ALL_CATEGORY != 0 else { return nil }
        return EhCategory.ordered.filter { b.category & $0.rawValue != 0 }.count
    }

    private var hasNonTextConditions: Bool {
        vm.builder.mode == .imageSearch || categoryCount != nil || vm.builder.advanceSearch != -1
    }

    private var showsHeader: Bool {
        hasNonTextConditions || vm.isModified || !(vm.resultCount ?? "").isEmpty
    }

    private var resultText: String? {
        ResultSummaryBar.onlineCount(vm.resultCount, loaded: vm.items.count)
    }

    @ViewBuilder
    private var headerBar: some View {
        if showsHeader {
            VStack(alignment: .leading, spacing: 6) {
                if hasNonTextConditions {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            if vm.builder.mode == .imageSearch {
                                FilterChip(title: "以图搜图", systemImage: "photo") {
                                    resetConditions()
                                }
                            }
                            if let n = categoryCount {
                                FilterChip(title: "\(n) 个分类", onTap: { sheet = .filter }) {
                                    vm.clearCategories()
                                }
                            }
                            if vm.builder.advanceSearch != -1 {
                                let label = vm.builder.minRating > 0
                                    ? "高级搜索 · ≥\(vm.builder.minRating) 星"
                                    : "高级搜索"
                                FilterChip(title: label, onTap: { sheet = .filter }) {
                                    vm.clearAdvancedSearch()
                                }
                            }
                        }
                    }
                }
                if vm.isModified {
                    ResultSummaryBar(text: resultText, resetTitle: "重置") { resetConditions() }
                } else if let resultText {
                    ResultSummaryBar(text: resultText)
                }
            }
        }
    }

    // MARK: 标题

    private var navigationTitle: String {
        if let title, !title.isEmpty { return title }
        return Self.defaultTitle(for: builder, displayTag: displayTag)
    }

    static func defaultTitle(for b: ListUrlBuilder, displayTag: (String) -> String = { $0 }) -> String {
        switch b.mode {
        case .normal:
            if let k = b.keyword, !k.isEmpty { return k }
            return "首页"
        case .subscription: return "订阅"
        case .whatsHot: return "热门"
        case .uploader: return b.keyword ?? "上传者"
        case .tag: return displayTag(b.keyword ?? "标签")
        case .imageSearch: return "以图搜图"
        case .topList: return "排行榜"
        case .filter: return b.keyword ?? "搜索"
        }
    }

    private func displayTag(_ tag: String) -> String {
        let parts = tag.split(separator: ":", maxSplits: 1).map(String.init)
        if parts.count == 2 {
            return model.displayNamespace(parts[0]) + ":" + model.displayTag(parts[1], namespace: parts[0])
        }
        return model.displayTag(tag)
    }

    // MARK: 工具栏

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            Button {
                sheet = .quickSearch
            } label: {
                Label("快速搜索", systemImage: "bookmark")
            }
            ListSearchButton { search.present() }
            Menu {
                Picker("布局", selection: model.binding(\.listMode)) {
                    Label("列表", systemImage: "list.bullet").tag(EhSettings.ListMode.detail)
                    Label("网格", systemImage: "square.grid.2x2").tag(EhSettings.ListMode.thumb)
                }
                Section {
                    if vm.supportsFilter {
                        Button {
                            sheet = .filter
                        } label: {
                            Label(filterMenuTitle, systemImage: FilterMenuIcon.systemName(active: filterActive))
                        }
                    }
                    Button {
                        sheet = .imageSearch
                    } label: {
                        Label("以图搜图", systemImage: "photo.badge.magnifyingglass")
                    }
                    Button {
                        sheet = .jump
                    } label: {
                        Label("跳转", systemImage: vm.isNewStylePaging ? "calendar" : "arrow.right.to.line")
                    }
                    .disabled(!vm.canJump)
                    Button {
                        if let info = vm.items.randomElement() { navigate(.gallery(info, origin: vm.listID)) }
                    } label: {
                        Label("随机打开", systemImage: "shuffle")
                    }
                    .disabled(vm.items.isEmpty)
                    Button {
                        Task { await vm.refresh() }
                    } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }
                }
            } label: {
                Label("更多", systemImage: MoreMenuIcon.systemName)
            }
        }
    }

    private var filterActive: Bool {
        categoryCount != nil || vm.builder.advanceSearch != -1
    }

    private var filterMenuTitle: String {
        var parts: [String] = []
        if let n = categoryCount { parts.append("\(n) 个分类") }
        if vm.builder.advanceSearch != -1 { parts.append("高级搜索") }
        return parts.isEmpty ? "筛选与高级搜索" : "筛选（\(parts.joined(separator: " · "))）"
    }

    @ViewBuilder
    private func sheetView(_ kind: SheetKind) -> some View {
        switch kind {
        case .filter:
            AdvancedSearchSheet(builder: vm.keywordSearchBase(),
                                defaultCategories: model.setting(\.defaultCategories)) { b in
                vm.apply(b)
            }
            .environment(model)
        case .imageSearch:
            ImageSearchSheet { b in
                vm.apply(b)
            }
            .presentationDetents([.large])
        case .quickSearch:
            QuickSearchView(current: vm.builder, suggestedName: quickSearchName) { b in
                vm.apply(b)
            }
            .environment(model)
        case .jump:
            JumpSheet(vm: vm)
                .presentationDetents(vm.isNewStylePaging ? [.large] : [.medium])
        }
    }

    private var quickSearchName: String {
        let b = vm.builder
        if let k = b.keyword, !k.isEmpty {
            return b.mode == .tag ? displayTag(k) : k
        }
        return Self.defaultTitle(for: b)
    }

    // MARK: 搜索

    /// 执行搜索（键盘搜索键、点搜索历史）。输入的是站内链接时直接打开
    private func performSearch(_ query: String, forcedScope: BrowseSearchScope? = nil) {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("http"), let route = EhUrlRoute.parseEhUrl(text) {
            switch route {
            case let .galleryDetail(gid, token):
                open(.galleryToken(gid: gid, token: token))
                return
            case let .galleryList(b):
                open(.list(b, title: nil))
                return
            case let .galleryPage(gid, pToken, page):
                resolveGalleryPage(gid: gid, pToken: pToken, page: page)
                return
            default:
                break
            }
        }
        SearchHistoryStore.shared.add(text)
        let effectiveScope = forcedScope ?? scope
        vm.search(GalleryListModel.sanitizedText(text, for: effectiveScope), scope: effectiveScope)
    }

    /// 点按搜索历史：若历史记录带站点搜索语法（如 `f:"..."` / `uploader:`），在关键词范围下提交避免破坏路径
    private func searchHistory(_ query: String) {
        search.text = query
        let isSyntax = query.contains("$") || query.contains("\"") || query.lowercased().hasPrefix("uploader:")
        performSearch(query, forcedScope: isSyntax ? .keyword : scope)
        search.endEditingBySubmit()
    }

    private func handleSuggestedLink(_ link: BrowseSearchSuggestions.LinkTarget) {
        switch link {
        case let .route(route):
            open(route)
        case let .galleryPage(gid, pToken, page):
            resolveGalleryPage(gid: gid, pToken: pToken, page: page)
        }
    }

    private func resolveGalleryPage(gid: Int64, pToken: String, page: Int) {
        search.endEditingBySubmit()
        model.toast.show("正在解析画廊链接…", systemImage: "link")
        Task {
            do {
                let token = try await model.api.getGalleryToken(gid: gid, gtoken: pToken, page: page)
                navigate(.galleryToken(gid: gid, token: token))
            } catch {
                if !GalleryDetailModel.isCancellation(error) { model.toast.error(error) }
            }
        }
    }

    /// 从搜索框打开页面：先收起搜索框
    private func open(_ route: Route) {
        search.endEditingBySubmit()
        navigate(route)
    }

    private func updateTagSuggestions(_ text: String) {
        suggestTask?.cancel()
        guard scope != .uploader else {
            tagSuggestions = []
            return
        }
        let keyword = scope == .keyword ? TagSuggestionHelper.pendingKeyword(in: text) : text.trimmingCharacters(in: .whitespaces)
        guard !keyword.isEmpty, let translation = model.tagTranslation else {
            tagSuggestions = []
            return
        }
        suggestTask = Task {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let result = await Task.detached(priority: .userInitiated) {
                translation.suggest(keyword)
            }.value
            guard !Task.isCancelled else { return }
            tagSuggestions = result
        }
    }
}
