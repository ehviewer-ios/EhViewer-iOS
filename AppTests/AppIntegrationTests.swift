import Testing
import UIKit
import EhCore
import EhStorage
import EhNetwork
import EhSpider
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

@MainActor @Suite(.serialized) struct AppIntegrationTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let suite = UUID().uuidString

    private func fixture() throws -> AppModel {
        let settings = try #require(EhSettings(suiteName: suite))
        let model = AppModel(directories: AppDirectories(root: root), settings: settings,
                             database: try .inMemory(), transport: OfflineTestTransport(), startServices: false)
        #expect(model.startupError == nil)
        return model
    }

    private func cleanup() {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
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
}
