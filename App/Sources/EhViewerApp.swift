import SwiftUI

#if EH_OFFLINE_TESTS
/// 测试宿主不创建生产数据库、注册后台任务或发起首页请求。
@main
struct OfflineTestHost: App {
    var body: some Scene { WindowGroup { Color.clear } }
}
#else
@main
struct EhViewerApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let model = AppModel()
        _model = State(initialValue: model)
        BackgroundDownloads.register(model: model)
        DownloadNotifier.shared.start(model)
        SearchFieldCaret.install()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background: BackgroundDownloads.didEnterBackground()
            case .active: BackgroundDownloads.willEnterForeground()
            case .inactive: BackgroundDownloads.willResignActive()
            default: break
            }
        }
    }
}
#endif
