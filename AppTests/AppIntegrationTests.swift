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
}
