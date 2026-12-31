import Testing
import UIKit
import UserNotifications
import WidgetKit
import EhCore
import EhStorage
import EhNetwork
import EhSpider
import EhTransfer
@testable import EhViewer

/// 所有测试仅使用临时数据和系统绘制的纯色页。网络访问在传输层拦截。
private struct OfflineTestTransport: HTTPTransport {
    func send(_ request: EhHTTPRequest) async throws -> EhHTTPResponse {
        throw URLError(.notConnectedToInternet)
    }

    func download(_ request: EhHTTPRequest, to fileURL: URL, progress: EhDownloadProgress?) async throws -> EhHTTPResponse {
        throw URLError(.notConnectedToInternet)
    }
}

private struct LoginPageTransport: HTTPTransport {
    func send(_ request: EhHTTPRequest) async throws -> EhHTTPResponse {
        if request.method == .post {
            return EhHTTPResponse(status: 302, headers: ["Location": "/bounce_login.php"], url: request.url)
        }
        return EhHTTPResponse(status: 200, headers: ["Content-Type": "text/html"],
                              body: Data("<html><form action='bounce_login.php'>Sign in</form></html>".utf8),
                              url: request.url)
    }
    func download(_ request: EhHTTPRequest, to fileURL: URL, progress: EhDownloadProgress?) async throws -> EhHTTPResponse {
        throw URLError(.notConnectedToInternet)
    }
}

private final class ScriptedTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let handler: (EhHTTPRequest) throws -> EhHTTPResponse

    init(_ handler: @escaping (EhHTTPRequest) throws -> EhHTTPResponse) {
        self.handler = handler
    }

    func send(_ request: EhHTTPRequest) async throws -> EhHTTPResponse {
        try lock.withLock { try handler(request) }
    }

    func download(_ request: EhHTTPRequest, to fileURL: URL, progress: EhDownloadProgress?) async throws -> EhHTTPResponse {
        throw URLError(.notConnectedToInternet)
    }
}

@MainActor @Suite(.serialized) struct AppIntegrationTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let suite = UUID().uuidString

    private func fixture(locked: Bool = false, transport: any HTTPTransport = OfflineTestTransport()) throws -> AppModel {
        let settings = try #require(EhSettings(suiteName: suite))
        settings.enableFingerprint = locked
        let model = AppModel(directories: AppDirectories(root: root), settings: settings,
                             database: try .inMemory(), transport: transport, startServices: false)
        #expect(model.startupError == nil)
        return model
    }

    private func cleanup() {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    @Test("下载通知只响应点开操作，兼容旧版进度、逐本结果和异常提醒")
    func downloadNotificationActions() {
        func opens(_ id: String, route: String? = nil, action: String = UNNotificationDefaultActionIdentifier) -> Bool {
            let content = UNMutableNotificationContent()
            if let route { content.userInfo["route"] = route }
            let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
            return DownloadNotifier.opensDownloads(request, action: action)
        }
        for id in ["download-all", "download-recovery-progress", "download-42", "archive-17",
                   "download-suspended", "download-509"] {
            #expect(opens(id))
            #expect(!opens(id, route: "downloads", action: UNNotificationDismissActionIdentifier))
        }
        #expect(opens("new", route: "downloads"))
        #expect(!opens("download-all", route: "other"))
        #expect(!opens("other"))
        let activities = Bundle.main.object(forInfoDictionaryKey: "NSUserActivityTypes") as? [String]
        #expect(activities?.contains(NSUserActivityTypeLiveActivity) == true)
    }

    @Test("下载通知等待前台解锁，收起阅读器并回到下载列表，普通唤醒不跳转")
    func downloadNotificationRouting() throws {
        defer { cleanup() }
        let model = try fixture(locked: true)
        let router = model.router
        router.selectedTab = .me
        model.openPendingDownloadNotification(isActive: true)
        #expect(router.selectedTab == .me)
        let reader = ReaderRequest(source: .archive(root, title: "Forest"))
        model.readerRequest = reader
        router.pendingRoute = .settings(.about)
        router.pendingDownloadNotification = true
        model.openPendingDownloadNotification(isActive: false)
        #expect(router.selectedTab == .me)
        #expect(router.pendingDownloadNotification)
        #expect(model.lock.isLocked)
        model.openPendingDownloadNotification(isActive: true)
        #expect(router.pendingDownloadNotification)
        #expect(model.readerRequest == reader)
        model.lock.isEnabled = false
        model.openPendingDownloadNotification(isActive: true)
        #expect(router.selectedTab == .downloads)
        #expect(model.readerRequest == nil)
        #expect(router.pendingRoute == nil)
        #expect(router.dismissSheetsTick == 1)
        #expect(router.popToRootTab == .downloads)
        #expect(router.popToRootTick == 1)
        #expect(!router.pendingDownloadNotification)
        model.openPendingDownloadNotification(isActive: true)
        #expect(router.popToRootTick == 1)
        router.pendingDownloadNotification = true
        model.openPendingDownloadNotification(isActive: true)
        #expect(router.popToRootTick == 2)
        router.tabSelection = .history
        #expect(router.selectedTab == .history)
        router.tabSelection = .history
        #expect(router.popToRootTab == .history)
    }

    private func album(_ model: AppModel) async throws -> DownloadInfo {
        let dir = root.appendingPathComponent("Landscape")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 60, height: 90))
        for i in 0..<5 {
            let bytes = renderer.pngData { ctx in
                UIColor(hue: CGFloat(i) / 5, saturation: 0.6, brightness: 0.8, alpha: 1).setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 60, height: 90))
            }
            try bytes.write(to: dir.appendingPathComponent("\(i).png"))
        }
        return try await model.downloads.importFolder(dir)
    }

    @Test(arguments: [false, true])
    func historyResumesLocalItemAfterClosingReader(archive: Bool) async throws {
        defer { cleanup() }
        let model = try fixture()
        var info = try await album(model)
        if archive {
            let dir = try #require(model.downloads.downloadDirectory(for: info.gid))
            let file = try GalleryCBZExporter.exportItem(.init(info: info, sourceURL: dir),
                                                          to: root.appendingPathComponent("Forest.cbz"))
            info = try await model.downloads.importArchive(file)
            #expect(DownloadManager.isLocalArchive(info))
        }
        model.resumeReading(info.galleryInfo)
        let first = ReaderViewModel(request: try #require(model.readerRequest))
        await first.start(model: model)
        #expect(first.pageCount == 5)
        first.jump(to: 3)
        first.close()
        for _ in 0..<100 where model.readingProgressRevision == 0 { try await Task.sleep(for: .milliseconds(10)) }
        let history = try #require(try model.database.allHistory().first)
        #expect(history.gid == info.gid)
        #expect(await model.readProgress(gid: history.gid, token: history.token) == 3)
        model.resumeReading(history.galleryInfo)
        let second = ReaderViewModel(request: try #require(model.readerRequest))
        await second.start(model: model)
        #expect(second.currentPage == 3)
        second.close()
        for _ in 0..<100 where model.readingProgressRevision < 2 { try await Task.sleep(for: .milliseconds(10)) }
        await model.downloads.resetAllReadingProgress()
        #expect(await model.readProgress(gid: history.gid, token: history.token) == nil)
    }

    @Test func loginPageMustNotConfirmCloudMove() async throws {
        defer { cleanup() }
        let app = try fixture(transport: LoginPageTransport())
        app.settings.recentFavCat = FavoritesModel.local
        app.cookieStore.setLoginCookies(memberId: "9", passHash: "offline")
        app.refreshSignInState()
        let item = GalleryInfo(gid: 42, token: "0123456789", title: "Forest")
        try app.database.putLocalFavorites([item])
        let list = FavoritesModel()
        list.start(app)
        try #require(list.isLocal && app.isSignedIn)
        try #require(try app.database.containLocalFavorites(gid: 42))
        await list.modify([item], to: .cloud(2))
        #expect(try app.database.containLocalFavorites(gid: 42))
        #expect(app.resolved(item).favoriteSlot != 2)
    }

    @Test func staleArchiveCannotReadShareOrDeleteOtherOwnersFile() async throws {
        defer { cleanup() }
        let app = try fixture()
        let archive = try #require(app.activeArchiveDir)
        let old = root.appendingPathComponent("old-container/archive/forest.cbz")
        let current = archive.appendingPathComponent("forest.cbz")
        let album = try await album(app)
        let dir = try #require(app.downloads.downloadDirectory(for: album.gid))
        try GalleryCBZExporter.exportItem(.init(info: album, sourceURL: dir), to: current)
        app.downloads.addDownload([
            DownloadInfo(gid: 501, token: "", title: "old", archiveUri: old.absoluteString),
            DownloadInfo(gid: 502, token: "", title: "new", archiveUri: current.absoluteString)
        ])
        try #require(!FileManager.default.fileExists(atPath: old.path))
        try #require(FileManager.default.fileExists(atPath: current.path))
        let stale = try #require(app.downloads.downloadInfo(501))
        let owner = try #require(app.downloads.downloadInfo(502))
        let checks = await app.downloads.checkDownloadFiles([501, 502], archiveDirectory: archive)
        #expect(checks.first { $0.gid == 501 }?.outcome == .conflict)
        var archives = DownloadDisplay.archiveIndex(app)
        #expect(try archives.url(for: owner) == current)
        #expect(throws: DownloadConflict.self) { try archives.url(for: stale) }
        app.resumeReading(stale.galleryInfo)
        #expect(app.readerRequest == nil)
        #expect(!DownloadCBZExportHelper.canExport(stale, model: app))
        #expect(DownloadCBZExportHelper.buildItems(from: [owner, stale], model: app).map(\.info.gid) == [502])
        await #expect(throws: SpiderImportError.noImages) {
            try await DownloadCBZExportHelper.prepareSingleShare(stale, model: app)
        }
        DownloadImporter.delete([501], deleteFiles: true, model: app)
        #expect(app.downloads.containDownloadInfo(502))
        #expect(FileManager.default.fileExists(atPath: current.path))

        app.downloads.addDownload([DownloadInfo(gid: 503, token: "", archiveUri: current.absoluteString)])
        DownloadImporter.delete([502], deleteFiles: true, model: app)
        #expect(FileManager.default.fileExists(atPath: current.path))
        DownloadImporter.delete([503], deleteFiles: true, model: app)
        #expect(!FileManager.default.fileExists(atPath: current.path))
    }

    @Test func cleanupSkipsDuplicatePagesButStillRemovesIncompleteDownload() async throws {
        defer { cleanup() }
        let app = try fixture()
        let root = try #require(app.activeDownloadDir)
        let bytes = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).pngData { ctx in
            ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        for gid in [42, 43] as [Int64] {
            let dir = root.appendingPathComponent("\(gid)-Forest")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try bytes.write(to: dir.appendingPathComponent("00000001.png"))
            if gid == 42 {
                let jpg = try #require(UIImage(data: bytes)?.jpegData(compressionQuality: 0.9))
                try jpg.write(to: dir.appendingPathComponent("00000001.jpg"))
                try bytes.write(to: dir.appendingPathComponent("00000002.png"))
            }
            let info = DownloadInfo(gid: gid, token: "0123456789", state: DownloadInfo.stateFinish)
            try SpiderInfo(gid: gid, token: info.token, pages: 2).write(to: dir.appendingPathComponent(".ehviewer"))
            try app.downloads.registerDirectory(info, dirname: dir.lastPathComponent)
        }
        let result = await app.cleanInvalidDownloads()
        #expect(result.count == 1)
        #expect(try DownloadManager.downloadedPages(in: root.appendingPathComponent("42-Forest"), total: 2) == 2)
        #expect(app.downloads.downloadState(42) == DownloadInfo.stateFinish)
        #expect(try DownloadManager.downloadedPages(in: root.appendingPathComponent("43-Forest"), total: 2) == 0)
        #expect(app.downloads.downloadState(43) == DownloadInfo.stateNone)
    }

    @Test func unlistedAlbumKeepsFilesAndExplainsHowToImport() async throws {
        defer { cleanup() }
        let app = try fixture()
        let local = try await album(app)
        let dir = try #require(app.downloads.downloadDirectory(for: local.gid))
        DownloadImporter.delete([local.gid], deleteFiles: false, model: app)
        let checks = try await app.restoreDownloadItems()
        #expect(checks.first?.detail.contains("重新导入原文件夹") == true)
        #expect(app.downloads.downloadInfo(local.gid) == nil)
        #expect(try DownloadManager.downloadedPages(in: dir, total: 5) == 5)
    }

    @Test func freshAccountMustNotInheritOldFavoriteOverride() async throws {
        defer { cleanup() }
        let app = try fixture()
        app.cookieStore.setLoginCookies(memberId: "9", passHash: "offline")
        app.refreshSignInState()
        app.recordFavoriteChange(gid: 42, slot: 1, name: "A")
        app.recordFavoriteChange(gid: 43, slot: -1, name: nil)
        app.signOut()
        await app.webSignOutTask?.value
        app.cookieStore.setLoginCookies(memberId: "10", passHash: "offline")
        app.refreshSignInState()
        let fresh = GalleryInfo(gid: 42, token: "0123456789", favoriteSlot: 3, favoriteName: "B")
        #expect(app.resolved(fresh).favoriteSlot == 3)
        #expect(app.resolved(fresh).favoriteName == "B")
        #expect(app.resolved(GalleryInfo(gid: 43, token: "1234567890")).favoriteSlot == -1)
    }

    @Test func transferredAlbumShouldOpenOffline() async throws {
        defer { cleanup() }
        let app = try fixture()
        let downloads = try #require(app.activeDownloadDir)
        let sender = EhDatabaseTransferStore(database: try .inMemory(), downloadRoot: nil)
        let receiver = EhDatabaseTransferStore(database: app.database, downloadRoot: downloads)
        try sender.database.putDownloadInfo(DownloadInfo(gid: 57, token: "local", title: "Forest",
                                                        state: DownloadInfo.stateFinish, archiveUri: "local-album:source"))
        let rows = try sender.downloadItems()
        try #require(rows.count == 1)
        try receiver.addDownloadItems(rows)
        let dir = downloads.appendingPathComponent("57-Forest")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 60, height: 90)).pngData { ctx in
            ctx.fill(CGRect(x: 0, y: 0, width: 60, height: 90))
        }
        try image.write(to: dir.appendingPathComponent("00000001.png"))
        try SpiderInfo(gid: 57, token: "local", pages: 1).write(to: dir.appendingPathComponent(".ehviewer"))
        try receiver.putDownloadDirname(gid: 57, dirname: dir.lastPathComponent)
        app.downloads.reloadFromDatabase()
        await app.downloads.reconcileDownloadFiles([57])
        let row = try #require(app.downloads.downloadInfo(57))
        try #require(row.state == DownloadInfo.stateFinish)
        app.resumeReading(row.galleryInfo)
        #expect(DownloadManager.isLocalAlbum(row))
        guard case .directory(_, _, 57) = app.readerRequest?.source else {
            Issue.record("已完成的互传相册没有打开本地目录阅读器")
            return
        }
        let reader = ReaderViewModel(request: try #require(app.readerRequest))
        await reader.start(model: app)
        #expect(reader.pageCount == 1)
        reader.close()
    }

    @Test func galleryProgressUsesOnlyMatchingIdentity() async throws {
        defer { cleanup() }
        let model = try fixture()
        let cache = try #require(model.downloads.spiderInfoCache)
        let token = "0123456789"
        cache.write(SpiderInfo(startPage: 2, gid: 56, token: token, pages: 7))
        #expect(await model.readProgress(gid: 56, token: token) == 2)
        #expect(await model.readProgress(gid: 56, token: "unrelated") == nil)
        let root = try #require(model.activeDownloadDir)
        let dir = root.appendingPathComponent("56-Park")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try SpiderInfo(startPage: 4, gid: 56, token: token, pages: 7).write(to: dir.appendingPathComponent(".ehviewer"))
        try model.database.saveDownload(.init(gid: 56, token: token), dirname: "56-Park")
        model.downloads.reloadFromDatabase()
        #expect(await model.readProgress(gid: 56, token: token) == 4)
        #expect(await model.readProgress(gid: 56, token: "unrelated") == nil)
    }

    @Test func downloadRepairAndSearch() async throws {
        defer { cleanup() }
        let model = try fixture()
        let info = DownloadInfo(gid: 12, token: "abcdef1234", title: "Forest", state: DownloadInfo.stateFinish)
        model.downloads.addDownload([info])
        let checks = try await model.restoreDownloadItems()
        #expect(checks.first?.outcome == .missing)
        let dir = try #require(model.activeDownloadDir).appendingPathComponent("12-Forest")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try SpiderInfo(gid: 12, token: info.token, pages: 1).write(to: dir.appendingPathComponent(".ehviewer"))
        try Data([1]).write(to: dir.appendingPathComponent("00000001.jpg"))
        let repaired = try await model.restoreDownloadItems()
        #expect(repaired.first?.outcome == .repaired)
        #expect(model.downloads.downloadState(12) == DownloadInfo.stateFinish)

        let search = DownloadSearch()
        var request = DownloadSearch.Request(text: "forest l:chinese$", label: .all, state: .finished, sort: .default,
                                              japanese: false, records: 0, tags: 0, sizes: 0)
        func run(_ req: DownloadSearch.Request, tags: [String]) async throws -> [Int64] {
            try await search.run(req, order: model.downloads.order, infos: model.downloads.infos,
                                 tags: [12: tags], sizes: [:])
        }
        #expect(try await run(request, tags: ["language:chinese"]) == [12])
        #expect(try await run(request, tags: ["language:english"]) == [])
        request.text = "旅行"
        model.downloads.addLabel("旅行")
        model.downloads.changeLabel([12], to: "旅行")
        #expect(try await run(request, tags: ["language:english"]) == [12])
    }

    @Test func sizeCacheFollowsRelinkAndRemoval() async throws {
        defer { cleanup() }
        let model = try fixture()
        let info = try await album(model)
        let cache = DownloadSizeCache()
        await cache.refresh(model: model)
        let size = try #require(cache.size(info.gid))
        #expect(size > 0)
        let revision = cache.revision
        await cache.refresh(model: model)
        #expect(cache.revision == revision)
        let source = root.appendingPathComponent("Landscape")
        try FileManager.default.removeItem(at: source.appendingPathComponent("0.png"))
        try await model.downloads.relinkDownload(info.gid, to: source, archiveDirectory: nil)
        await cache.refresh(model: model)
        #expect(try #require(cache.size(info.gid)) < size)
        model.deleteDownload(gid: info.gid, deleteFiles: false)
        await cache.refresh(model: model)
        #expect(cache.size(info.gid) == nil)
    }

    @Test func spreadGeometryAndDirections() throws {
        defer { cleanup() }
        let model = try fixture()
        var config = ReaderConfig(model: model)
        #expect(!config.landscapeSpreads)
        #expect(ReaderSpread.pageLabel(1, pages: 5, paired: true) == "1–2")
        #expect(ReaderSpread.pageLabel(4, pages: 5, paired: true) == "5")
        config.landscapeSpreads = true
        for direction in EhSettings.ReadingDirection.allCases {
            config.direction = direction
            for pages in 1...8 {
                for size in [CGSize(width: 1024, height: 768), CGSize(width: 650, height: 460), CGSize(width: 768, height: 1024)] {
                    for idiom in [UIUserInterfaceIdiom.pad, .phone] {
                        let layout = ReaderSpread(pages: pages, config: config, size: size, idiom: idiom)
                        let paired = direction != .topToBottom && pages > 1 && size.width == 1024 && idiom == .pad
                        #expect(layout.columns == (paired ? 2 : 1))
                        for page in 0..<pages {
                            let screen = layout.screen(for: page)
                            #expect((0..<layout.count).contains(screen))
                            #expect(layout.firstPage(on: screen) == page / layout.columns * layout.columns)
                        }
                    }
                }
            }
        }
    }

    @Test(arguments: [false, true])
    func readerTurnsAndRotates(rtl: Bool) async throws {
        defer { cleanup() }
        let model = try fixture()
        let info = try await album(model)
        model.settings.readingDirection = rtl ? .rightToLeft : .leftToRight
        model.settings.landscapeSpreads = true
        model.resumeReading(info.galleryInfo)
        let vm = ReaderViewModel(request: try #require(model.readerRequest))
        await vm.start(model: model)
        defer { vm.close() }
        let vc = ReaderViewController(viewModel: vm, config: ReaderConfig(model: model))
        func layout(_ width: CGFloat, _ height: CGFloat) {
            vc.view.frame = CGRect(x: 0, y: 0, width: width, height: height)
            vc.view.setNeedsLayout()
            vc.view.layoutIfNeeded()
        }
        layout(1024, 768)
        let columns = UIDevice.current.userInterfaceIdiom == .pad ? 2 : 1
        let cv = try #require(vc.view.subviews.compactMap { $0 as? UICollectionView }.first)
        let flow = try #require(cv.collectionViewLayout as? UICollectionViewFlowLayout)
        func visiblePages() -> [Int] {
            cv.layoutIfNeeded()
            return cv.indexPathsForVisibleItems.map { rtl ? 4 - $0.item : $0.item }.sorted()
        }
        #expect(flow.itemSize.width * CGFloat(columns) == cv.bounds.width)
        #expect(visiblePages() == Array(0..<columns))
        #expect(cv.contentSize.width == CGFloat((5 + columns - 1) / columns) * cv.bounds.width)
        #expect(vc.turnNext(animated: false))
        #expect(vm.currentPage == columns)
        #expect(visiblePages() == Array(columns..<(columns * 2)))
        vm.jump(to: 4)
        #expect(visiblePages() == [4])
        #expect(!vc.turnNext(animated: false))
        #expect(vc.turnPrevious(animated: false))
        #expect(vm.currentPage == 4 - columns)
        vm.jump(to: 3)
        layout(768, 1024)
        #expect(vm.currentPage == 3 && flow.itemSize.width == cv.bounds.width)
        #expect(visiblePages() == [3])
        layout(1024, 768)
        #expect(vm.currentPage == 3)
        #expect(visiblePages() == (columns == 2 ? [2, 3] : [3]))
        let inputs = Set((vc.keyCommands ?? []).compactMap(\.input))
        #expect(inputs.isSuperset(of: [UIKeyCommand.inputPageUp, UIKeyCommand.inputPageDown,
                                      UIKeyCommand.inputHome, UIKeyCommand.inputEnd, " "]))
    }

    @Test func cleanupPreservesLocalAlbumHiddenDirsAndMappedGalleries() async throws {
        defer { cleanup() }
        let app = try fixture()
        let dlRoot = try #require(app.activeDownloadDir)
        let local = try await album(app)
        let localDir = try #require(app.downloads.downloadDirectory(for: local.gid))
        // 故意删除本地相册其中一张图片并确认 cleanInvalidDownloads 不清空本地相册
        try FileManager.default.removeItem(at: localDir.appendingPathComponent("00000005.png"))
        // 隐藏目录不被扫描或删除
        let hiddenDir = dlRoot.appendingPathComponent(".keep")
        try FileManager.default.createDirectory(at: hiddenDir, withIntermediateDirectories: true)
        // 为画廊 88 建立正常映射目录与孤立空目录
        let validDir = dlRoot.appendingPathComponent("88-Valid")
        let orphanEmpty = dlRoot.appendingPathComponent("88-OldEmpty")
        try FileManager.default.createDirectory(at: validDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: orphanEmpty, withIntermediateDirectories: true)
        let png = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).pngData { ctx in
            ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        try png.write(to: validDir.appendingPathComponent("00000001.png"))
        try SpiderInfo(gid: 88, token: "0123456789", pages: 1).write(to: validDir.appendingPathComponent(".ehviewer"))
        try app.downloads.registerDirectory(DownloadInfo(gid: 88, token: "0123456789", state: DownloadInfo.stateFinish),
                                            dirname: "88-Valid")

        _ = await app.cleanInvalidDownloads()
        #expect(FileManager.default.fileExists(atPath: hiddenDir.path))
        #expect(try DownloadManager.downloadedPages(in: localDir, total: 5) == 4)
        #expect(app.downloads.downloadState(local.gid) == DownloadInfo.stateFinish)
        #expect(!FileManager.default.fileExists(atPath: orphanEmpty.path))
        // 删除孤立空目录不能把已映射画廊 88 重置为未下载
        #expect(app.downloads.downloadState(88) == DownloadInfo.stateFinish)
        // 仅含 localToken 的本地相册仍被识别为本地项
        let legacyLocalAlbum = DownloadInfo(gid: 89, token: DownloadManager.localToken, state: DownloadInfo.stateFinish)
        #expect(DownloadDisplay.isLocal(legacyLocalAlbum))
        #expect(DownloadStateFilter.localImport.matches(legacyLocalAlbum))
    }

    @Test func appLockGenerationPreventsStaleUnlockAndDeepLinkValidatesToken() async throws {
        defer { cleanup() }
        let app = try fixture(locked: true)
        let lock = app.lock
        let gate = AsyncStream<Void>.makeStream()
        let authTask = Task {
            await lock.authenticate(reason: "test") { _ in
                for await _ in gate.stream { break }
                return .success
            }
        }
        try await Task.sleep(for: .milliseconds(20))
        // 认证进行中重新进入后台并锁定：旧认证结果必须被丢弃
        lock.lock()
        gate.continuation.yield(())
        gate.continuation.finish()
        let unlocked = await authTask.value
        #expect(!unlocked)
        #expect(lock.isLocked)
        #expect(!lock.suppressInactiveShield)

        // 正常解锁后，Face ID 弹窗收起前短暂的 inactive 不再覆盖隐私遮罩，但进入后台必须立即遮罩
        let freshUnlocked = await lock.authenticate(reason: "test") { _ in .success }
        #expect(freshUnlocked)
        #expect(!lock.isLocked)
        #expect(lock.suppressInactiveShield)
        #expect(!OverlayWindowController.shouldShowPrivacyShield(
            shieldEnabled: true, isLocked: lock.isLocked, phase: .inactive,
            suppressInactiveShield: lock.suppressInactiveShield
        ))
        #expect(OverlayWindowController.shouldShowPrivacyShield(
            shieldEnabled: true, isLocked: lock.isLocked, phase: .background,
            suppressInactiveShield: lock.suppressInactiveShield
        ))

        // 回到 active 后清除抑制，后续切入多任务切换器（inactive）恢复遮罩
        lock.clearInactiveShieldSuppression()
        #expect(!lock.suppressInactiveShield)
        #expect(OverlayWindowController.shouldShowPrivacyShield(
            shieldEnabled: true, isLocked: lock.isLocked, phase: .inactive,
            suppressInactiveShield: lock.suppressInactiveShield
        ))

        // 重新锁屏时锁屏页本身覆盖全屏，不重复叠加隐私遮罩
        lock.lock()
        #expect(lock.isLocked)
        #expect(!lock.suppressInactiveShield)
        #expect(!OverlayWindowController.shouldShowPrivacyShield(
            shieldEnabled: true, isLocked: lock.isLocked, phase: .inactive,
            suppressInactiveShield: lock.suppressInactiveShield
        ))

        // 锁屏状态下外部链接被暂存
        let validURL = try #require(URL(string: "ehviewer://g/42/0123456789"))
        app.handleOpenURL(validURL)
        #expect(app.pendingOpenURL == validURL)
        #expect(app.router.pendingRoute == nil)

        // 解锁后校验 token：非法 token 与非正 gid 拒绝，合法 token 正常路由
        lock.isEnabled = false
        app.pendingOpenURL = nil
        app.handleOpenURL(try #require(URL(string: "ehviewer://g/42/not-a-token")))
        #expect(app.router.pendingRoute == nil)
        app.handleOpenURL(try #require(URL(string: "ehviewer://g/0/0123456789")))
        #expect(app.router.pendingRoute == nil)
        app.handleOpenURL(validURL)
        #expect(app.router.pendingRoute == .galleryToken(gid: 42, token: "0123456789"))
    }

    @Test func directAccountSwitchClearsAccountStateAndMasksSignedOutPatches() throws {
        defer { cleanup() }
        let app = try fixture()
        app.cookieStore.setLoginCookies(memberId: "9", passHash: "a")
        app.refreshSignInState()
        app.settings.favCat = (0..<10).map { "A-\($0)" }
        app.settings.favCount = Array(repeating: 7, count: 10)
        app.recordFavoriteChange(gid: 42, slot: 1, name: "A-1")
        app.recordRatingChange(gid: 42, rating: 4.5, rated: true)
        app.recordFavoriteChange(gid: 43, slot: -1, name: nil)

        // 直接换号 B（未调用 signOut）也必须清掉 A 的收藏夹名/计数与云端补丁
        app.cookieStore.setLoginCookies(memberId: "10", passHash: "b")
        app.refreshSignInState()
        #expect(app.settings.favCat[1] == "Favorites 1")
        #expect(app.settings.favCount[1] == 0)
        let resolved42 = app.resolved(GalleryInfo(gid: 42, token: "0123456789", favoriteSlot: 4, favoriteName: "B-4"))
        #expect(resolved42.favoriteSlot == 4 && !resolved42.rated)
        #expect(app.resolved(GalleryInfo(gid: 43, token: "1234567890")).favoriteSlot == -1)

        // 退出登录后即使有残余状态也不得露出云端收藏或已评分标记
        app.signOut()
        let signedOutResolved = app.resolved(GalleryInfo(gid: 42, token: "0123456789", rated: true, favoriteSlot: 2, favoriteName: "X"))
        #expect(signedOutResolved.favoriteSlot == -2 && signedOutResolved.favoriteName == nil && !signedOutResolved.rated)

        // 搜索短前缀标签展开为完整命名空间
        #expect(GalleryListModel.sanitizedText("f:\"sole female$\"", for: .tag) == "female:sole female")
    }

    @Test func readerDecoderInvalidationDropsStaleDecodedImage() async throws {
        defer { cleanup() }
        let imgURL = root.appendingPathComponent("page.png")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let red = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).pngData { ctx in
            UIColor.red.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        }
        try red.write(to: imgURL)
        let decoder = ReaderImageDecoder()
        let policy: ReaderImageDecoder.Policy = .page(maxDimension: 256)
        var called = false
        let op = decoder.decode(imgURL, policy: policy) { _ in called = true }
        // 在解码完成前失效该路径
        decoder.invalidate(imgURL)
        op.waitUntilFinished()
        try await Task.sleep(for: .milliseconds(30))
        #expect(!called)
        #expect(decoder.cached(imgURL, policy: policy) == nil)
    }

    @Test("恢复下载项：50 条双批次重试合并、本地历史兜底、NFD 清洗、时间戳保留与未选残片清理")
    func recoveryMultiBatchRetryFallbackAndCleanup() async throws {
        defer { cleanup() }
        var batch1Attempts = 0
        let transport = ScriptedTransport { req in
            let body = req.body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            guard req.url.path == "/api.php" else {
                throw URLError(.notConnectedToInternet)
            }
            if body.contains("[1002,\"") {
                batch1Attempts += 1
                if batch1Attempts == 1 {
                    return EhHTTPResponse(status: 503, headers: ["Content-Type": "text/html"],
                                          body: Data("<html>busy</html>".utf8), url: req.url)
                }
            }
            var entries: [String] = []
            for gid: Int64 in 1001...1050 {
                let token = String(format: "%010d", gid)
                guard body.contains("[\(gid),\"\(token)\"]") else { continue }
                if gid == 1005 || gid == 1006 {
                    entries.append("{\"gid\":\(gid),\"error\":\"Removed\"}")
                } else {
                    entries.append("""
                    {"gid":\(gid),"token":"\(token)","title":"Remote Title \(gid)","title_jpn":"日本語 \(gid)","category":"Manga","thumb":"https://ehgt.org/t/\(gid).jpg","uploader":"up\(gid)","posted":"1700000000","filecount":"1","rating":"4.52","tags":["language:chinese","artist:demo"]}
                    """)
                }
            }
            let payload = "{\"gmetadata\":[\(entries.joined(separator: ","))]}"
            return EhHTTPResponse(status: 200, headers: ["Content-Type": "application/json"],
                                  body: Data(payload.utf8), url: req.url)
        }

        let app = try fixture(transport: transport)
        let downloadRoot = try #require(app.activeDownloadDir)
        let fm = FileManager.default
        let png = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).pngData { ctx in
            UIColor.blue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }

        // 预置 gid 1005 的 HISTORY 记录，验证 gdata 单条失败时走本地历史兜底
        let hist1005 = GalleryInfo(
            gid: 1005, token: String(format: "%010d", 1005), title: "History Fallback 1005",
            titleJpn: "履歴タイトル", thumb: "https://ehgt.org/h/1005.jpg",
            category: .artistCG, posted: "2026-12-20 10:00", uploader: "histUser",
            rating: 4.5, simpleLanguage: "ZH"
        )
        try app.database.putHistoryInfo([HistoryInfo(hist1005, time: 1_760_000_000_000)])

        // 创建 50 个完整未入库目录
        for gid: Int64 in 1001...1050 {
            let token = String(format: "%010d", gid)
            let dirname = gid == 1006 ? "1006-か\u{3099}タ\u{3099}ンシ\u{3099}ョン" : "\(gid)-Folder-\(gid)"
            let dir = downloadRoot.appendingPathComponent(dirname, isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try png.write(to: dir.appendingPathComponent("00000001.png"))
            try SpiderInfo(gid: gid, token: token, pages: 1).write(to: dir.appendingPathComponent(".ehviewer"))

            if gid == 1001 {
                // 带完整 eh-metadata.json 与本地 .thumb：离线零请求保留原始时间与标签
                let sidecar = GallerySidecarMetadata(
                    gid: 1001, token: token, title: "Sidecar Title 1001", titleJpn: "伴生タイトル",
                    category: EhCategory.doujinshi.rawValue, posted: "2026-11-11 11:11",
                    uploader: "sidecarUser", rating: 4.8, pages: 1, simpleLanguage: "ZH",
                    downloadLabel: "ArchiveLabel", downloadTime: 1_700_000_000_000,
                    tags: ["language": ["chinese"], "artist": ["sidecar"]]
                )
                try sidecar.encodeJSON().write(to: dir.appendingPathComponent(GallerySidecarMetadata.filename))
                try png.write(to: dir.appendingPathComponent(DownloadManager.thumbFilename))
            } else if gid == 1002 {
                // 指定较早的目录创建时间，验证恢复不强行置顶到当前毫秒
                let past = Date(timeIntervalSince1970: 1_750_000_000)
                try fm.setAttributes([.creationDate: past, .modificationDate: past], ofItemAtPath: dir.path)
            }
        }

        // 创建 2 个缺页残留目录 + 孤儿 DOWNLOAD_DIRNAME 映射
        for gid: Int64 in 2001...2002 {
            let token = String(format: "%010d", gid)
            let dir = downloadRoot.appendingPathComponent("\(gid)-Partial", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try png.write(to: dir.appendingPathComponent("00000001.png"))
            try SpiderInfo(gid: gid, token: token, pages: 5).write(to: dir.appendingPathComponent(".ehviewer"))
            try app.database.putDownloadDirname(gid: gid, dirname: dir.lastPathComponent)
        }

        let scan = try await app.scanDownloadRecovery()
        #expect(scan.completeItems.count == 50)
        #expect(scan.incompleteItems.count == 2)

        // 只恢复完整目录（模拟默认勾选完整目录、不选缺页残片）
        let restored = try await app.restoreUncataloguedDownloads(
            scan.completeItems, gdataBatchDelay: .zero, gdataRetryBaseDelay: .zero
        )
        #expect(restored.count == 50)
        #expect(batch1Attempts == 2)

        // 校验 1001（伴生元数据 + 原始时间戳与标签）
        let info1001 = try #require(app.downloads.downloadInfo(1001))
        #expect(info1001.title == "Sidecar Title 1001")
        #expect(info1001.label == "ArchiveLabel")
        #expect(info1001.time == 1_700_000_000_000)

        // 校验 1002（Batch 1 重试成功 + 保留目录时间）
        let info1002 = try #require(app.downloads.downloadInfo(1002))
        #expect(info1002.title == "Remote Title 1002")
        #expect(info1002.thumb == "https://ehgt.org/t/1002.jpg")
        #expect(info1002.category == EhCategory.manga.rawValue)
        #expect(info1002.time == 1_750_000_000_000)

        // 校验 1005（gdata 返回 error 时自动走 HISTORY 本地兜底）
        let info1005 = try #require(app.downloads.downloadInfo(1005))
        #expect(info1005.title == "History Fallback 1005")
        #expect(info1005.thumb == "https://ehgt.org/h/1005.jpg")
        #expect(info1005.category == EhCategory.artistCG.rawValue)
        #expect(info1005.uploader == "histUser")
        #expect(abs(info1005.rating - 4.5) < 0.001)

        // 校验 1006（无 gdata 与历史时去 GID- 前缀且转 NFC）
        let info1006 = try #require(app.downloads.downloadInfo(1006))
        #expect(info1006.title == "がダンジョン")
        #expect(info1006.title == info1006.title?.precomposedStringWithCanonicalMapping)

        // 校验 Batch 1 与 Batch 2 其余 46 条全部补全
        for gid: Int64 in 1003...1050 where gid != 1005 && gid != 1006 {
            let item = try #require(app.downloads.downloadInfo(gid))
            #expect(item.title == "Remote Title \(gid)")
            #expect(item.thumb == "https://ehgt.org/t/\(gid).jpg")
            #expect(item.category == EhCategory.manga.rawValue)
            #expect(abs(item.rating - 4.52) < 0.001)
        }

        // 清理未选的 2 个缺页残片目录并同步清除 DOWNLOAD_DIRNAME
        let cleaned = try await app.cleanUncataloguedDownloads(scan.incompleteItems)
        #expect(cleaned == 2)
        for gid: Int64 in 2001...2002 {
            #expect(app.downloads.downloadInfo(gid) == nil)
            #expect(try app.database.downloadDirname(gid: gid) == nil)
            #expect(!fm.fileExists(atPath: downloadRoot.appendingPathComponent("\(gid)-Partial").path))
        }
    }

    @Test("残缺下载记录在加载详情页与执行元数据补齐时自动自愈，并保留原时间与标签")
    func bareDownloadSelfHealsOnDetailLoadAndMetadataRepair() async throws {
        defer { cleanup() }
        let detailHTML = #"""
        <html><body>
        <script>
        var gid = 7001;
        var token = "1111111111";
        var apiuid = 12345;
        var apikey = "abcdef1234567890";
        </script>
        <div class="gm">
          <div id="gd1"><div style="width:250px; height:356px; background:transparent url(https://ehgt.org/t/7001_250.jpg) 0 0 no-repeat"></div></div>
          <h1 id="gn">Healed From Detail</h1>
          <h1 id="gj">詳細から修復</h1>
          <div id="gdc"><div class="cs">Doujinshi</div></div>
          <div id="gdn"><a href="#">detailUploader</a></div>
          <div id="gdd"><table><tbody>
            <tr><td class="gdt1">Posted:</td><td class="gdt2">2026-12-25 12:34</td></tr>
            <tr><td class="gdt1">Length:</td><td class="gdt2">10 pages</td></tr>
          </tbody></table></div>
          <span id="rating_count">42</span>
          <span id="rating_label">Average: 4.65</span>
          <div id="gdf">Add to Favorites</div>
        </div>
        <div id="taglist"><table><tbody><tr><td class="tc">language:</td><td><div><a id="ta_language:chinese">chinese</a></div></td></tr></tbody></table></div>
        <table class="ptt"><tbody><tr><td class="ptds"><a href="#">1</a></td><td class="ptdd">&gt;</td></tr></tbody></table>
        </body></html>
        """#
        let gdataJSON = #"""
        {"gmetadata":[
          {"gid":7002,"token":"2222222222","title":"Healed From Gdata","title_jpn":"API修復","category":"Game CG",
           "thumb":"https://ehgt.org/t/7002.jpg","uploader":"apiUploader","posted":"1700000000",
           "filecount":"15","rating":"4.33","tags":["language:english","artist:api"]},
          {"gid":7003,"token":"3333333333","title":"Healed From Backfill","title_jpn":"一括修復","category":"Non-H",
           "thumb":"https://ehgt.org/t/7003.jpg","uploader":"backfillUser","posted":"1700000000",
           "filecount":"1","rating":"4.80","tags":["language:chinese","artist:backfill"]}
        ]}
        """#
        let transport = ScriptedTransport { req in
            if req.url.path == "/api.php" {
                return EhHTTPResponse(status: 200, headers: ["Content-Type": "application/json"],
                                      body: Data(gdataJSON.utf8), url: req.url)
            }
            if req.url.path.contains("/g/7001/1111111111") {
                return EhHTTPResponse(status: 200, headers: ["Content-Type": "text/html"],
                                      body: Data(detailHTML.utf8), url: req.url)
            }
            throw URLError(.notConnectedToInternet)
        }

        let app = try fixture(transport: transport)
        let bare1 = DownloadInfo(
            gid: 7001, token: "1111111111", title: "7001-raw",
            thumb: nil, category: EhCategory.unknown.rawValue,
            posted: nil, uploader: nil, rating: 0,
            state: DownloadInfo.stateFinish, legacy: 0, time: 1_700_000_055_555, label: "DetailLabel"
        )
        let bare2 = DownloadInfo(
            gid: 7002, token: "2222222222", title: "7002-raw",
            thumb: nil, category: EhCategory.unknown.rawValue,
            posted: nil, uploader: nil, rating: 0,
            state: DownloadInfo.stateNone, legacy: 3, time: 1_700_000_066_666, label: "ApiLabel"
        )
        let bare3 = DownloadInfo(
            gid: 7003, token: "3333333333", title: "7003-raw",
            thumb: nil, category: EhCategory.unknown.rawValue,
            posted: nil, uploader: nil, rating: 0,
            state: DownloadInfo.stateFinish, legacy: 0, time: 1_700_000_077_777, label: "BackfillLabel"
        )
        let dir7003 = try #require(app.activeDownloadDir).appendingPathComponent("7003-raw", isDirectory: true)
        try FileManager.default.createDirectory(at: dir7003, withIntermediateDirectories: true)
        try SpiderInfo(gid: 7003, token: "3333333333", pages: 1).write(to: dir7003.appendingPathComponent(".ehviewer"))
        app.downloads.addDownload([bare1, bare2])
        try app.downloads.registerDirectory(bare3, dirname: dir7003.lastPathComponent)
        // 预先写入 Gallery_Tags，验证即便已有标签缓存，backfillAllDownloadMetadata 仍会修复残缺基础元数据
        try app.database.saveGalleryTags(GalleryTags(gid: 7003, namespacedTags: ["language:chinese"]))
        #expect(DownloadManager.hasIncompleteMetadata(bare1))
        #expect(DownloadManager.hasIncompleteMetadata(bare2))
        #expect(DownloadManager.hasIncompleteMetadata(bare3))

        // 1. 打开详情页加载后自动回写修复 DOWNLOADS
        let detailModel = GalleryDetailModel(gid: 7001, token: "1111111111")
        await detailModel.load(app)
        #expect(detailModel.error == nil)
        let healed1 = try #require(app.downloads.downloadInfo(7001))
        #expect(!DownloadManager.hasIncompleteMetadata(healed1))
        #expect(healed1.title == "Healed From Detail")
        #expect(healed1.titleJpn == "詳細から修復")
        #expect(healed1.thumb == "https://ehgt.org/t/7001_250.jpg")
        #expect(healed1.category == EhCategory.doujinshi.rawValue)
        #expect(healed1.uploader == "detailUploader")
        #expect(healed1.posted == "2026-12-25 12:34")
        #expect(abs(healed1.rating - 4.65) < 0.001)
        #expect(healed1.time == 1_700_000_055_555)
        #expect(healed1.label == "DetailLabel")
        #expect(healed1.state == DownloadInfo.stateFinish)

        // 2. 下载开始/完成后触发的 gdata 自愈同样修复 DOWNLOADS 并保存标签
        await app.repairDownloadMetadata(for: [7002], batchDelay: .zero, retryBaseDelay: .zero)
        let healed2 = try #require(app.downloads.downloadInfo(7002))
        #expect(!DownloadManager.hasIncompleteMetadata(healed2))
        #expect(healed2.title == "Healed From Gdata")
        #expect(healed2.titleJpn == "API修復")
        #expect(healed2.thumb == "https://ehgt.org/t/7002.jpg")
        #expect(healed2.category == EhCategory.gameCG.rawValue)
        #expect(healed2.uploader == "apiUploader")
        #expect(abs(healed2.rating - 4.33) < 0.001)
        #expect(healed2.time == 1_700_000_066_666)
        #expect(healed2.label == "ApiLabel")
        #expect(healed2.state == DownloadInfo.stateNone)
        #expect(try app.database.queryGalleryTags(gid: 7002)?.namespacedTags.contains("artist:api") == true)

        // 3. 「更新画廊元数据」也能修复已有标签但基础信息残缺的记录并落盘最新 eh-metadata.json
        let result = await app.backfillAllDownloadMetadata(gdataBatchDelay: .zero, gdataRetryBaseDelay: .zero)
        #expect(result.written == 1 && result.failed == 0)
        let healed3 = try #require(app.downloads.downloadInfo(7003))
        #expect(healed3.title == "Healed From Backfill")
        #expect(healed3.category == EhCategory.nonH.rawValue)
        #expect(healed3.time == 1_700_000_077_777)
        #expect(healed3.label == "BackfillLabel")
        let writtenSidecar = GalleryMetadataWriter.read(in: dir7003).sidecar
        #expect(writtenSidecar?.title == "Healed From Backfill")
        #expect(writtenSidecar?.downloadLabel == "BackfillLabel")
    }
}
