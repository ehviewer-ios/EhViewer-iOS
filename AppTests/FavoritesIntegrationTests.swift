import Foundation
import Testing
import EhCore
import EhStorage
import EhNetwork
@testable import EhViewer

/// 只处理内存中生成的请求。两个测试账号分别返回不同的订阅列表。
private actor FavoritesTestTransport: HTTPTransport {
    private var blocked = true
    private(set) var cloudHasFavorite = true
    private(set) var postAccounts: [String] = []
    private(set) var watchedAccounts: [String] = []

    func resume() { blocked = false }

    func send(_ request: EhHTTPRequest) async throws -> EhHTTPResponse {
        let cookie = request.headers["Cookie"] ?? ""
        let account = cookie.contains("ipb_member_id=10") ? "B" : cookie.contains("ipb_member_id=9") ? "A" : "?"
        if request.method == .post {
            postAccounts.append(account)
            if let data = request.body, String(decoding: data, as: UTF8.self).contains("favcat=favdel") {
                // 模拟站点执行单条删除后，客户端未能收到响应。
                cloudHasFavorite = false
                throw URLError(.networkConnectionLost)
            }
            for _ in 0..<1000 where blocked { try await Task.sleep(for: .milliseconds(10)) }
            if blocked { throw URLError(.timedOut) }
        }

        let body: String
        switch request.url.path {
        case "/watched":
            watchedAccounts.append(account)
            body = Self.list(account == "A" ? 101 : 102)
        case "/favorites.php":
            let folders = (0..<10).map { "<div class='fp'><b>1</b><i></i><span>Folder \($0)</span></div>" }.joined()
            let gid = request.method == .post ? 301 : request.url.query?.contains("favcat=2") == true ? 202 : 201
            body = "<div class='ido'>\(folders)<div class='fp fps'></div></div>" + Self.list(gid)
        default:
            body = "<html><script>window.close()</script></html>"
        }
        return EhHTTPResponse(status: 200, headers: ["Content-Type": "text/html"], body: Data(body.utf8), url: request.url)
    }

    private static func list(_ id: Int) -> String {
        """
        <div class="searchnav"></div><div class="itg">
          <div><div class="glname"><a href="https://e-hentai.org/g/\(id)/0123456789/">Forest \(id)</a></div></div>
        </div>
        """
    }

    func download(_ request: EhHTTPRequest, to fileURL: URL, progress: EhDownloadProgress?) async throws -> EhHTTPResponse {
        throw URLError(.notConnectedToInternet)
    }
}

@MainActor @Suite(.serialized) struct FavoritesIntegrationTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let suite = UUID().uuidString
    private let transport = FavoritesTestTransport()

    private func fixture() throws -> AppModel {
        let settings = try #require(EhSettings(suiteName: suite))
        settings.showGalleryPages = false
        settings.gallerySite = .e
        let app = AppModel(directories: AppDirectories(root: root), settings: settings,
                           database: try .inMemory(), transport: transport, startServices: false)
        app.cookieStore.setLoginCookies(memberId: "9", passHash: "offline")
        app.refreshSignInState()
        try #require(app.isSignedIn)
        return app
    }

    private func cleanup() {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    private func waitFor(_ ready: @MainActor () async -> Bool) async throws {
        for _ in 0..<400 {
            if await ready() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw URLError(.timedOut)
    }

    @Test(arguments: [1, 2])
    func stopBatchOnAccountChange(count: Int) async throws {
        defer { cleanup() }
        let app = try fixture()
        app.settings.recentFavCat = FavoritesModel.local
        let targets = [41, 42].prefix(count).map { GalleryInfo(gid: Int64($0), token: "0123456789", title: "Forest") }
        try app.database.putLocalFavorites(targets)
        let list = FavoritesModel()
        list.start(app)
        try #require(list.isLocal)
        let move = Task { await list.modify(targets, to: .cloud(2)) }
        try await waitFor { await transport.postAccounts.count == 1 }
        app.signOut()
        list.syncAccountState()
        await app.webSignOutTask?.value
        app.cookieStore.setLoginCookies(memberId: "10", passHash: "offline")
        app.refreshSignInState()
        list.syncAccountState()
        await transport.resume()
        await move.value
        let accounts = await transport.postAccounts
        #expect(accounts == ["A"])
        for target in targets { #expect(try app.database.containLocalFavorites(gid: target.gid)) }
    }

    @Test func oldResponseCannotReplaceDifferentFolder() async throws {
        defer { cleanup() }
        let app = try fixture()
        app.settings.recentFavCat = 1
        let list = FavoritesModel()
        list.start(app)
        try await waitFor { list.items.first?.gid == 201 }
        let selected = list.items
        let move = Task { await list.modify(selected, to: .delete) }
        try await waitFor { await transport.postAccounts.count == 1 }
        list.select(2)
        try await waitFor { list.items.first?.gid == 202 }
        await transport.resume()
        await move.value
        let ids = list.items.map(\.gid)
        #expect(list.favCat == 2)
        #expect(ids == [202])
    }

    @Test func subscriptionsRefreshWhenAccountChanges() async throws {
        defer { cleanup() }
        let app = try fixture()
        let list = GalleryListModel(builder: .init(mode: .subscription))
        list.start(app)
        try await waitFor { list.items.first?.gid == 101 }
        app.signOut()
        await app.webSignOutTask?.value
        app.cookieStore.setLoginCookies(memberId: "10", passHash: "offline")
        app.refreshSignInState()
        try #require(app.isSignedIn && app.site == .e)
        // BrowseTab 在切换来源后继续把缓存的模型交给 GalleryListView，后者再次调用 start。
        list.start(app)
        #expect(list.items.isEmpty)
        try await waitFor { list.items.first?.gid == 102 }
        let ids = list.items.map(\.gid)
        let accounts = await transport.watchedAccounts
        #expect(ids == [102])
        #expect(accounts == ["A", "B"])
    }

    @Test func editingSavedSearchRetainsCurrentScope() {
        for subscription in [false, true] {
            let list = GalleryListModel(builder: .init(mode: subscription ? .normal : .subscription))
            let saved = ListUrlBuilder(mode: subscription ? .subscription : .normal, keyword: "forest")
            list.apply(ListUrlBuilder(quickSearch: saved.toQuickSearch(name: "搜索")))
            list.search("forest park", scope: .keyword)
            #expect(list.builder.mode == saved.mode)
            #expect(list.builder.keyword == "forest park")
        }
    }

    @Test func failedLocalWriteDoesNotRemoveCloudFavorite() async throws {
        defer { cleanup() }
        let app = try fixture()
        try await app.database.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER reject_insert BEFORE INSERT ON LOCAL_FAVORITES
                BEGIN SELECT RAISE(ABORT, 'write failed'); END
                """)
        }
        let detail = GalleryDetailModel(info: GalleryInfo(gid: 42, token: "0123456789", favoriteSlot: 2))
        let error = await detail.addFavorite(slot: -1, note: nil, app, showErrorToast: false)
        #expect(error != nil)
        #expect(!detail.isLocalFavorite && detail.cloudFavorited)
        #expect(await transport.postAccounts.isEmpty)
    }

    @Test func detailKeepsLocalCopyWhenCloudResponseIsLost() async throws {
        defer { cleanup() }
        let app = try fixture()
        let item = GalleryInfo(gid: 42, token: "0123456789", title: "Forest", favoriteSlot: 2)
        let detail = GalleryDetailModel(info: item)
        let error = await detail.addFavorite(slot: -1, note: nil, app, showErrorToast: false)
        #expect(error?.localizedDescription.contains("已保存到本地") == true)
        #expect(await !transport.cloudHasFavorite)
        #expect(try app.database.containLocalFavorites(gid: item.gid))
        #expect(detail.isLocalFavorite)
    }
}
