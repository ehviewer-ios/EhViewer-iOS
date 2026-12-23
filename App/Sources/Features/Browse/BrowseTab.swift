import SwiftUI
import EhCore
import EhStorage

/// 浏览页的数据源（标题菜单切换）。对应 Android 抽屉中的 首页 / 订阅 / 热门 / 排行榜 / News
enum BrowseSource: String, CaseIterable, Hashable {
    case home, subscription, popular, topList, news

    var title: String {
        switch self {
        case .home: return "首页"
        case .subscription: return "订阅"
        case .popular: return "热门"
        case .topList: return "排行榜"
        case .news: return "资讯"
        }
    }

    var systemImage: String {
        switch self {
        case .home: return "house"
        case .subscription: return "tag"
        case .popular: return "flame"
        case .topList: return "trophy"
        case .news: return "newspaper"
        }
    }

    init(launchPage: EhSettings.LaunchPage) {
        switch launchPage {
        case .homepage: self = .home
        case .subscription: self = .subscription
        case .whatsHot: self = .popular
        }
    }
}

/// 浏览标签页：NavigationStack 根 + 标题菜单切换数据源
struct BrowseTab: View {
    @Environment(AppModel.self) private var model
    @State private var path = NavigationPath()
    @State private var source: BrowseSource?
    @State private var showSignIn = false
    /// 按数据源缓存列表状态，切换 首页 / 订阅 / 热门 / 排行榜 / 资讯 后再切回时保留已加载内容与筛选条件
    @State private var homeModel = GalleryListModel(builder: .home)
    @State private var subscriptionModel = GalleryListModel(builder: ListUrlBuilder(mode: .subscription))
    @State private var popularModel = GalleryListModel(builder: ListUrlBuilder(mode: .whatsHot))

    private var activeSource: BrowseSource {
        source ?? BrowseSource(launchPage: model.setting(\.launchPage))
    }

    var body: some View {
        NavigationStack(path: $path) {
            root
                .toolbarTitleMenu {
                    Picker("数据源", selection: sourceBinding) {
                        ForEach(BrowseSource.allCases, id: \.self) { s in
                            Label(s.title, systemImage: s.systemImage).tag(s)
                        }
                    }
                }
                .withAppRoutes()
        }
        .navigate(appendingTo: $path)
        .popToRoot(for: .browse, path: $path)
        .onAppear {
            if source == nil { source = BrowseSource(launchPage: model.setting(\.launchPage)) }
        }
        .onChange(of: model.accountSession) { _, _ in
            if !model.isSignedIn {
                subscriptionModel.clearForSignOut()
            }
        }
        // 外部链接请求打开的页面
        .onChange(of: model.router.pendingRoute, initial: true) { _, route in
            guard let route else { return }
            showSignIn = false
            path.append(route)
            model.router.pendingRoute = nil
        }
    }

    private var sourceBinding: Binding<BrowseSource> {
        Binding(get: { activeSource }, set: { source = $0 })
    }

    @ViewBuilder
    private var root: some View {
        switch activeSource {
        case .home:
            GalleryListView(viewModel: homeModel, title: BrowseSource.home.title)
                .id(BrowseSource.home)
        case .subscription:
            if model.isSignedIn {
                GalleryListView(viewModel: subscriptionModel, title: BrowseSource.subscription.title)
                    .id(BrowseSource.subscription)
            } else {
                ContentUnavailableView {
                    Label("需要登录", systemImage: "person.crop.circle.badge.questionmark")
                } description: {
                    Text("登录后可以查看订阅标签的画廊。")
                } actions: {
                    Button("登录") { showSignIn = true }
                        .buttonStyle(.borderedProminent)
                }
                .sheet(isPresented: $showSignIn) { SignInSheet() }
                    .navigationTitle(BrowseSource.subscription.title)
                    .navigationBarTitleDisplayMode(.inline)
            }
        case .popular:
            GalleryListView(viewModel: popularModel, title: BrowseSource.popular.title)
                .id(BrowseSource.popular)
        case .topList:
            TopListView()
        case .news:
            NewsView()
        }
    }
}
