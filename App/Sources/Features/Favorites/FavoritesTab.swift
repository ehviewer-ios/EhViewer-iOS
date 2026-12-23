import SwiftUI
import EhCore
import EhStorage

/// 收藏标签页。对应 Android `FavoritesScene`：
/// 收藏夹切换（全部 / 0–9 / 本地，标题菜单）、云端分页加载、搜索、排序（收藏时间 / 发布时间）、
/// 多选批量移动 / 删除 / 下载、下拉刷新、按日期跳转、随机打开、列表 / 网格。
struct FavoritesTab: View {
    @Environment(AppModel.self) private var model
    @State private var path = NavigationPath()
    @State private var vm = FavoritesModel()

    @State private var editMode: EditMode = .inactive
    @State private var selection = Set<Int64>()
    @State private var search = SubmittedSearchState()
    @State private var committedLocalQuery = ""
    @State private var confirmDelete = false
    @State private var pendingSingleDelete: GalleryInfo?
    @State private var showJump = false
    @State private var showSignIn = false

    var body: some View {
        let items = vm.visibleItems
        NavigationStack(path: $path) {
            content(items)
                .navigationTitle(navigationTitleText)
                .navigationBarTitleDisplayMode(.inline)
                .toolbarTitleMenu {
                    if !isEditing { folderPicker }
                }
                .toolbar { toolbarContent }
                .toolbar(isEditing ? .hidden : .automatic, for: .tabBar)
                .submittedSearch(search,
                                 committed: { vm.isLocal ? committedLocalQuery : (vm.keyword ?? "") },
                                 prompt: "搜索\(vm.name(of: vm.favCat))",
                                 resultText: resultText(items.count),
                                 onSubmit: { text in
                                     if vm.isLocal {
                                         committedLocalQuery = text.trimmingCharacters(in: .whitespacesAndNewlines)
                                         vm.localFilter = committedLocalQuery
                                     } else {
                                         vm.search(text)
                                     }
                                 },
                                 onClear: {
                                     clearSearch()
                                 },
                                 onEdit: { text in
                                     if vm.isLocal { vm.localFilter = text }
                                 },
                                 onEndEditing: {
                                     if vm.isLocal { vm.localFilter = committedLocalQuery }
                                 })
                .environment(\.editMode, $editMode)
                .confirmationDialog("取消收藏 \(selectedItems.count) 项？", isPresented: $confirmDelete,
                                    titleVisibility: .visible) {
                    Button("取消收藏", role: .destructive) { modifySelected(.delete) }
                } message: {
                    Text("选中的画廊将从\(vm.name(of: vm.favCat))中移除。")
                }
                .confirmationDialog(
                    "取消收藏此画廊？",
                    isPresented: Binding(get: { pendingSingleDelete != nil }, set: { if !$0 { pendingSingleDelete = nil } }),
                    titleVisibility: .visible
                ) {
                    Button("取消收藏", role: .destructive) {
                        if let target = pendingSingleDelete {
                            pendingSingleDelete = nil
                            Task { await vm.removeSingle(target) }
                        }
                    }
                } message: {
                    if let target = pendingSingleDelete {
                        Text("“\(model.title(of: target))”将从\(vm.name(of: vm.favCat))中移除。")
                    }
                }
                .sheet(isPresented: $showJump) {
                    FavoritesDateJumpSheet(
                        favOrder: vm.favOrder,
                        onJump: { vm.jump(to: $0) },
                        onJumpLatest: { vm.jumpToLatest() }
                    )
                    .presentationDetents([.large])
                }
                .sheet(isPresented: $showSignIn) { SignInSheet() }
                .sensoryFeedback(.selection, trigger: selection)
                .withAppRoutes()
        }
        .navigate(appendingTo: $path)
        .popToRoot(for: .favorites, path: $path)
        .onChange(of: model.router.dismissSheetsTick) { _, _ in
            showJump = false
            showSignIn = false
        }
        .task { vm.start(model) }
        .onChange(of: model.accountSession) { _, _ in
            exitEditing()
            pendingSingleDelete = nil
            confirmDelete = false
            vm.syncAccountState()
        }
        .onChange(of: model.site) { _, _ in
            exitEditing()
            pendingSingleDelete = nil
            confirmDelete = false
            vm.reloadForSiteChange()
        }
        .onChange(of: vm.favCat) { _, _ in
            committedLocalQuery = ""
            search.isPresented = false
            exitEditing()
        }
    }

    private var isEditing: Bool { editMode.isEditing }

    private var navigationTitleText: String {
        if isEditing {
            return selection.isEmpty ? "选择项目" : "已选择 \(selection.count) 项"
        }
        return vm.name(of: vm.favCat)
    }

    private var canMove: Bool { !vm.isLocal || model.isSignedIn }

    private var isSearchDisabled: Bool {
        if vm.isLocal { return vm.localItems.isEmpty }
        return !model.isSignedIn
    }

    private func clearSearch() {
        if vm.isLocal {
            committedLocalQuery = ""
            vm.localFilter = ""
        } else {
            vm.search(nil)
        }
    }

    // MARK: 收藏夹选择

    private var favCatBinding: Binding<Int> {
        Binding(get: { vm.favCat }, set: { vm.select($0) })
    }

    @ViewBuilder
    private var folderPicker: some View {
        Picker("收藏夹", selection: favCatBinding) {
            if !model.isSignedIn {
                Section {
                    Label("本地收藏（\(vm.localCount)）", systemImage: "iphone")
                        .tag(FavoritesModel.local)
                }
            }
            Section {
                Label("全部收藏（\(vm.count(of: FavoritesModel.all))）", systemImage: "heart.text.square")
                    .tag(FavoritesModel.all)
            }
            Section {
                ForEach(0..<10, id: \.self) { i in
                    Label("\(vm.name(of: i))（\(vm.count(of: i))）", systemImage: "\(i).circle")
                        .tag(i)
                }
            }
            if model.isSignedIn {
                Section {
                    Label("本地收藏（\(vm.localCount)）", systemImage: "iphone")
                        .tag(FavoritesModel.local)
                }
            }
        }
    }

    // MARK: 内容

    @ViewBuilder
    private func content(_ items: [GalleryInfo]) -> some View {
        if vm.isLocal {
            if !vm.localLoaded {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if items.isEmpty {
                let searching = !vm.localFilter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ContentUnavailableView {
                    Label(searching ? "没有匹配的收藏" : "还没有本地收藏",
                          systemImage: searching ? "magnifyingglass" : "heart")
                } description: {
                    if !searching {
                        Text("在画廊长按菜单或详情页中可加入本地收藏。")
                    }
                } actions: {
                    if searching, !search.isPresented {
                        Button("清除搜索") { clearSearch() }
                    }
                }
            } else {
                galleryList(items)
            }
        } else if !model.isSignedIn || isNotSignedInError {
            signInPrompt
        } else if items.isEmpty {
            switch vm.phase {
            case .idle, .loading:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed:
                ScrollView {
                    ErrorStateView(error: vm.lastError ?? EhError.other("未知错误")) {
                        Task { await vm.refresh() }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 60)
                }
                .refreshable { await vm.refresh() }
            case .loaded:
                ScrollView {
                    VStack {
                        previousButton
                        ContentUnavailableView {
                            Label(vm.keyword == nil ? "收藏夹是空的" : "没有找到收藏",
                                  systemImage: vm.keyword == nil ? "heart" : "magnifyingglass")
                        } actions: {
                            if vm.keyword != nil {
                                Button("清除搜索") { clearSearch() }
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 60)
                    }
                }
                .refreshable { await vm.refresh() }
            }
        } else {
            galleryList(items)
        }
    }

    private var isNotSignedInError: Bool {
        guard vm.phase == .failed, let e = vm.lastError as? EhError else { return false }
        if case .notSignedIn = e { return true }
        return false
    }

    private var signInPrompt: some View {
        ContentUnavailableView {
            Label("需要登录", systemImage: "person.crop.circle.badge.questionmark")
        } description: {
            Text("登录后可查看云端收藏。本地收藏无需登录即可使用。")
        } actions: {
            Button("登录") { showSignIn = true }
                .buttonStyle(.borderedProminent)
            Button("查看本地收藏") { vm.select(FavoritesModel.local) }
        }
    }

    @ViewBuilder
    private func galleryList(_ items: [GalleryInfo]) -> some View {
        if model.setting(\.listMode) == .thumb {
            gridView(items)
        } else {
            listView(items)
        }
    }

    private func listView(_ items: [GalleryInfo]) -> some View {
        List(selection: Binding(get: { selection }, set: { if isEditing { selection = $0 } })) {
            header(items.count)
                .selectionDisabled()
            previousButton
                .selectionDisabled()
            ForEach(Array(items.enumerated()), id: \.element.gid) { index, info in
                NavigationLink(value: Route.gallery(info)) {
                    GalleryRow(info: info, thumbWidth: model.setting(\.detailSize) == .short ? 64 : 84) {
                        if let state = model.downloadState(gid: info.gid) {
                            HStack { Spacer(); GalleryDownloadBadge(state: state) }
                        }
                    }
                }
                .tag(info.gid)
                .contextMenu { contextMenu(info) } preview: {
                    GalleryContextPreview(info: info).environment(model)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive) {
                        pendingSingleDelete = info
                    } label: {
                        Label("取消收藏", systemImage: "heart.slash")
                    }
                }
                .onAppear { if index >= items.count - 6 { vm.loadMore() } }
            }
            if !vm.isLocal {
                LoadMoreFooter(state: vm.footer, onAppear: { vm.loadMore() }, retry: { vm.retryLoadMore() })
            }
        }
        .listStyle(.plain)
        .readableListWidth()
        .modifier(ConditionalRefreshable(enabled: !vm.isLocal) { await vm.refresh() })
    }

    private func gridView(_ items: [GalleryInfo]) -> some View {
        let minWidth = GalleryCellStyle.gridMinimumWidth(for: model.setting(\.thumbSize).rawValue)
        return ScrollView {
            header(items.count).padding(.horizontal, 16)
            previousButton
            LazyVGrid(columns: [GridItem(.adaptive(minimum: minWidth), spacing: 10)], spacing: 14) {
                ForEach(Array(items.enumerated()), id: \.element.gid) { index, info in
                    gridCell(info)
                        .onAppear { if index >= items.count - 6 { vm.loadMore() } }
                }
            }
            .padding(.horizontal, 12)
            if !vm.isLocal {
                LoadMoreFooter(state: vm.footer, onAppear: { vm.loadMore() }, retry: { vm.retryLoadMore() })
            }
        }
        .modifier(ConditionalRefreshable(enabled: !vm.isLocal) { await vm.refresh() })
    }

    @ViewBuilder
    private func gridCell(_ info: GalleryInfo) -> some View {
        let selected = selection.contains(info.gid)
        let cell = GalleryGridCell(info: info, downloadState: model.downloadState(gid: info.gid),
                                   isEditing: isEditing, isSelected: selected)
        if isEditing {
            Button { toggle(info.gid) } label: { cell }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
        } else {
            NavigationLink(value: Route.gallery(info)) { cell }
                .buttonStyle(.plain)
                .contextMenu { contextMenu(info) } preview: {
                    GalleryContextPreview(info: info).environment(model)
                }
        }
    }

    private func resultText(_ count: Int) -> String? {
        vm.isLocal ? "\(count) 项" : ResultSummaryBar.onlineCount(vm.resultCount, loaded: count)
    }

    @ViewBuilder
    private func header(_ count: Int) -> some View {
        if vm.isLocal ? !committedLocalQuery.isEmpty && !search.isPresented : vm.keyword != nil {
            ResultSummaryBar(text: resultText(count), resetTitle: "清除搜索", onReset: clearSearch)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16))
        }
    }

    @ViewBuilder
    private var previousButton: some View {
        if !vm.isLocal, vm.canLoadPrevious {
            HStack {
                Spacer()
                if vm.isLoadingPrevious {
                    ProgressView()
                } else {
                    Button {
                        vm.loadPrevious()
                    } label: {
                        Label("加载上一页", systemImage: "arrow.up.circle")
                            .font(.footnote)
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

    @ViewBuilder
    private func contextMenu(_ info: GalleryInfo) -> some View {
        GalleryContextMenu(info: info, onFavoriteChanged: { slot, name in
            vm.favoriteChanged(gid: info.gid, slot: slot, name: name)
        })
        if canMove {
            Section {
                Menu {
                    if !vm.isLocal {
                        Button {
                            Task { await vm.modify([info], to: .local) }
                        } label: {
                            Label("本地收藏", systemImage: "iphone")
                        }
                    }
                    if model.isSignedIn {
                        ForEach(0..<10, id: \.self) { i in
                            if i != vm.favCat {
                                Button(vm.name(of: i)) {
                                    Task { await vm.modify([info], to: .cloud(i)) }
                                }
                            }
                        }
                    }
                } label: {
                    Label("移动到其他收藏夹", systemImage: "folder")
                }
            }
        }
    }

    // MARK: 工具栏

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            if isEditing {
                let visible = vm.visibleItems
                let allSelected = !visible.isEmpty && visible.allSatisfy { selection.contains($0.gid) }
                Button(allSelected ? "取消全选" : "全选") {
                    selection = allSelected ? [] : Set(visible.map(\.gid))
                }
                .disabled(visible.isEmpty)
            } else if canSelect {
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
                if vm.isModifying {
                    ProgressView()
                        .accessibilityLabel(Text("正在处理"))
                }
                moreMenu
                ListSearchButton { search.present() }
                    .disabled(isSearchDisabled)
            }
        }
        if isEditing {
            ToolbarItemGroup(placement: .bottomBar) {
                let selected = selectedItems
                Button {
                    downloadSelected()
                } label: {
                    Label("下载", systemImage: "arrow.down.circle")
                }
                .disabled(selected.isEmpty)
                Spacer()
                if canMove {
                    moveMenu
                        .disabled(selected.isEmpty || vm.isModifying)
                    Spacer()
                }
                Button(role: .destructive) {
                    confirmDelete = true
                } label: {
                    Label("取消收藏", systemImage: "heart.slash")
                }
                .disabled(selected.isEmpty || vm.isModifying)
            }
        }
    }

    private var canSelect: Bool {
        !vm.visibleItems.isEmpty && (vm.isLocal || model.isSignedIn)
    }

    private var moveMenu: some View {
        Menu {
            if !vm.isLocal {
                Button {
                    modifySelected(.local)
                } label: {
                    Label("本地收藏", systemImage: "iphone")
                }
            }
            if model.isSignedIn {
                Section("云端收藏夹") {
                    ForEach(0..<10, id: \.self) { i in
                        if i != vm.favCat {
                            Button("\(vm.name(of: i))") { modifySelected(.cloud(i)) }
                        }
                    }
                }
            }
        } label: {
            Label("移动", systemImage: "folder")
        }
    }

    private var moreMenu: some View {
        Menu {
            Picker("布局", selection: model.binding(\.listMode)) {
                Label("列表", systemImage: "list.bullet").tag(EhSettings.ListMode.detail)
                Label("网格", systemImage: "square.grid.2x2").tag(EhSettings.ListMode.thumb)
            }
            if !vm.isLocal, model.isSignedIn {
                Picker("排序", selection: Binding(get: { vm.favOrder ?? "" }, set: { vm.setOrder($0) })) {
                    Label("按收藏时间", systemImage: "heart").tag("f")
                    Label("按发布时间", systemImage: "calendar").tag("p")
                }
                .pickerStyle(.menu)
                .disabled(vm.favOrder == nil)
                Section {
                    Button {
                        showJump = true
                    } label: {
                        Label("按日期跳转", systemImage: "calendar")
                    }
                    .disabled(!vm.canJump)
                    Button {
                        Task { await vm.refresh() }
                    } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }
                }
            }
            Button {
                if let info = vm.visibleItems.randomElement() { path.append(Route.gallery(info)) }
            } label: {
                Label("随机打开", systemImage: "shuffle")
            }
            .disabled(vm.visibleItems.isEmpty)
        } label: {
            Label("更多", systemImage: MoreMenuIcon.systemName)
        }
    }

    // MARK: 多选

    private var selectedItems: [GalleryInfo] {
        vm.visibleItems.filter { selection.contains($0.gid) }
    }

    private func toggle(_ gid: Int64) {
        if selection.contains(gid) { selection.remove(gid) } else { selection.insert(gid) }
    }

    private func exitEditing() {
        editMode = .inactive
        selection = []
    }

    /// 批量下载：逐个加入下载队列，只汇总提示一次
    private func downloadSelected() {
        guard !model.isMigratingDownloads else {
            model.toast.showError("正在迁移下载，请稍后重试")
            return
        }
        let targets = selectedItems
        exitEditing()
        guard !targets.isEmpty else { return }
        DownloadNotifier.shared.requestAuthorizationIfNeeded()
        model.warnCellularIfNeeded()
        let label = model.resolvedDefaultDownloadLabel()
        for info in targets { model.downloads.startDownload(info, label: label) }
        if let label { model.settings.recentDownloadLabel = label }
        Haptics.success()
        model.toast.show("已加入下载：\(targets.count) 个画廊", systemImage: "arrow.down.circle")
    }

    private func modifySelected(_ dst: FavoriteDestination) {
        let targets = selectedItems
        exitEditing()
        Task { await vm.modify(targets, to: dst) }
    }
}

/// 仅在启用下拉刷新时挂载 `.refreshable`（本地收藏实时订阅数据库，无需无效下拉刷新）
private struct ConditionalRefreshable: ViewModifier {
    let enabled: Bool
    let action: @MainActor @Sendable () async -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.refreshable { await action() }
        } else {
            content
        }
    }
}
