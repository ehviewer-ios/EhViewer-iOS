import Foundation
import SwiftUI
import EhCore
import EhNetwork
import EhStorage
import EhSpider

extension EhFilter: @retroactive EhGalleryFiltering {}

/// 组合根：持有所有长生命周期服务。见 docs/APP_DESIGN.md
@MainActor @Observable
final class AppModel {
    // MARK: 服务
    let directories: AppDirectories
    let settings: EhSettings
    let database: EhDatabase
    let cookieStore: EhCookieStore
    let http: EhHTTPClient
    let api: EhAPI
    let filter: EhFilter
    let tagUpdater: TagTranslationUpdater
    /// 共享阅读图片磁盘缓存（全局单实例，避免改设置时主线程重复扫盘与并发淘汰失步）
    let imageCache: ImageDiskCache?
    /// 阅读加载器注册表（在线阅读与下载共享）
    let loaderRegistry: GalleryLoaderRegistry
    let downloads: DownloadManager
    let archiver: ArchiverDownloader
    /// 下载画廊的标签（下载列表的标签搜索）
    let downloadTags: DownloadTagIndex
    let toast = ToastCenter()
    let lock: AppLockModel
    let router = Router()

    // MARK: 可观察状态
    /// 设置修改计数。读取设置的视图通过 `binding(_:)` 访问即可自动刷新
    private(set) var settingsRevision = 0
    private(set) var tagTranslation: TagTranslation?
    var isSignedIn: Bool
    var displayName: String?
    var avatarURL: String?
    /// 数据库或设置启动失败时的致命错误
    private(set) var startupError: String?
    private(set) var isMigratingDownloads = false
    /// 正在进行的存储读写操作计数（维护、导入数据库、导出 CBZ、补齐元数据等；非零时禁止迁移存储根目录）
    private(set) var storageOperationCount = 0
    var isStorageBusy: Bool { storageOperationCount > 0 }
    /// 供后台封面读写穿透读取的线程安全迁移标记（迁移期间暂停解析本地 `.thumb`）
    @ObservationIgnored private let migratingDownloadsFlag = LockedBool()
    /// 供后台服务（如 Wi-Fi 互传）线程安全读取当前下载根目录
    @ObservationIgnored private let activeDownloadDirBox = LockedValue<URL?>(nil)
    /// 当前要展示的阅读器
    var readerRequest: ReaderRequest?
    var readingProgressRevision = 0
    /// 锁屏状态下收到的外部链接，解锁后处理
    @ObservationIgnored var pendingOpenURL: URL?
    /// 外部 `/s/` 链接解析去重标记
    @ObservationIgnored var resolvingPageURL = false
    /// 登出后正在进行的 WebView Cookie 清理任务（网页登录前等待其完成，避免串回旧号）
    @ObservationIgnored var webSignOutTask: Task<Void, Never>?
    /// 登录后拉取昵称与头像的任务（退出或换号时取消，防止旧隐藏 WebView 覆盖新号 Cookie）
    @ObservationIgnored private var profileFetchTask: Task<Void, Never>?
    /// 正在通过 gdata 自愈元数据的画廊 gid（去重，避免开始与完成事件重复请求）
    @ObservationIgnored private var metadataRepairInFlight: Set<Int64> = []

    /// 跨页面同步的画廊状态补丁（详情页/收藏页/长按菜单改收藏或评分后，浏览与历史列表实时刷新）
    struct GalleryPatch: Equatable {
        var favoriteSlot: Int?
        var favoriteName: String??
        var rating: Float?
        var rated: Bool?
    }
    private(set) var galleryPatches: [Int64: GalleryPatch] = [:]
    /// 评论页更新后的最新评论列表（按 gid 同步回画廊详情页）
    private(set) var commentUpdates: [Int64: GalleryCommentList] = [:]
    private(set) var commentUpdatesRevision = 0

    var site: EhSite {
        get { _ = settingsRevision; return settings.gallerySite }
        set {
            settings.gallerySite = newValue
            settingsDidChange(network: true)
        }
    }

    init(directories dirs: AppDirectories = .standard(), settings: EhSettings = EhSettings(),
         database suppliedDatabase: EhDatabase? = nil, transport: HTTPTransport? = nil,
         startServices: Bool = true) {
        directories = dirs
        self.settings = settings
        settings.fixDefaultValue(regionCode: Locale.current.region?.identifier)
        lock = AppLockModel(settings: settings)

        var startupError: String?
        let db: EhDatabase
        do {
            db = try suppliedDatabase ?? EhDatabase(url: dirs.databaseURL)
        } catch {
            startupError = "数据库打开失败：\(error.localizedDescription)"
            // swiftlint:disable:next force_try
            db = try! EhDatabase.inMemory()
        }
        database = db
        db.maxHistoryCount = settings.historyInfoSize
        // 选项 A：全新安装默认私有隐藏；检测到老版本 Documents/download 数据时先保持可见，由用户一键迁入
        DownloadStorageMigrator.initializePrivacyDefaultIfNeeded(
            settings: settings, directories: dirs, database: db
        )
        filter = (try? EhFilter(database: db)) ?? { try! EhFilter(database: EhDatabase.inMemory()) }()

        let cookieFile = dirs.applicationSupport.appendingPathComponent("cookies.json")
        cookieStore = EhCookieStore(persistence: JSONFileCookiePersistence(fileURL: cookieFile))

        http = EhHTTPClient(config: Self.networkConfig(from: settings), cookieStore: cookieStore, transport: transport)

        let settingsRef = settings
        let cookieRef = cookieStore
        let filterRef = filter
        let dbRef = db
        let dirsRef = dirs
        let toastRef = toast
        let migratingRef = migratingDownloadsFlag
        let hooks = EhAPIHooks(
            galleryFilter: filterRef,
            isLocalFavorite: { gid in (try? dbRef.containLocalFavorites(gid: gid)) ?? false },
            isBlacklisted: { user in filterRef.isBlacklisted(user) },
            onEventPane: { html in
                guard settingsRef.showEhEvents else { return }
                let text = Self.plainEventText(from: html)
                guard !text.isEmpty else { return }
                Task { @MainActor in toastRef.show(text, systemImage: "sparkles") }
            },
            onParseError: { _, body in
                guard settingsRef.saveParseErrorBody, !body.isEmpty else { return }
                _ = dirsRef.saveParseErrorBody(body)
            }
        )
        api = EhAPI(client: http, hooks: hooks, environment: {
            EhAPIEnvironment(
                site: settingsRef.gallerySite,
                thumbResolution: settingsRef.thumbResolution.rawValue,
                fixThumbUrl: settingsRef.fixThumbUrl,
                showGalleryPages: settingsRef.showGalleryPages,
                isLogin: cookieRef.hasSignedIn
            )
        })

        let tagDir = dirs.filesDir("tag-translations") ?? dirs.applicationSupport
        tagUpdater = TagTranslationUpdater(client: http, directory: tagDir)

        let sharedImageCache = dirs.imageCacheDir.map {
            ImageDiskCache(directory: $0, readCacheSizeMB: settingsRef.readCacheSize, deferScan: true)
        }
        imageCache = sharedImageCache
        let spiderEnv = Self.spiderEnvironment(settings: settings, directories: dirs, database: db,
                                               http: http, imageCache: sharedImageCache)
        activeDownloadDirBox.value = spiderEnv.location.root
        let registry = GalleryLoaderRegistry(environment: spiderEnv)
        loaderRegistry = registry
        let manager = DownloadManager(database: db, registry: registry, location: spiderEnv.location,
                                      spiderInfoCache: spiderEnv.spiderInfoCache,
                                      downloadOrderAsc: settings.downloadOrderAsc, restorePending: true)
        downloads = manager
        // 先用内存已下载集合 O(1) 过滤，避免浏览页大量未下载封面在加载时争用 SQLite 读锁
        AppImagePipeline.configure(client: http) { [weak manager] gid in
            guard !migratingRef.value, manager?.hasDownloadedGallery(gid) == true else { return nil }
            let root = settingsRef.hideDownloadFiles ? dirsRef.privateDownloadDirURL : dirsRef.publicDownloadDirURL
            let location = DownloadLocation(root: root, database: dbRef, preferJapaneseTitle: settingsRef.showJpnTitle)
            return DownloadThumbStore.resolveThumbURL(gid: gid, location: location, database: dbRef)
        }
        let tagIndex = DownloadTagIndex(database: db)
        downloadTags = tagIndex
        let tempDir = dirs.tempDir ?? FileManager.default.temporaryDirectory
        archiver = ArchiverDownloader(
            provider: DefaultArchiveProvider(client: http, siteProvider: { settingsRef.gallerySite }),
            directory: dirs.archiverDir ?? tempDir,
            completion: { zip, info, _ in
                _ = try await manager.importDownloadedArchive(zip: zip, galleryInfo: info, tempDirectory: tempDir, deleteZip: false)
            }
        )

        isSignedIn = cookieStore.hasSignedIn
        displayName = settings.displayName
        avatarURL = settings.avatar
        self.startupError = startupError
        tagIndex.onTagsSaved = { [weak self] gids in
            self?.syncSidecarMetadata(for: gids)
        }

        guard startServices else { return }
        Task {
            _ = await self.loadTagTranslation()
            self.syncMissingDownloadFilesInBackground()
        }
        Task { await self.archiver.resumePending() }
        Task.detached(priority: .utility) {
            sharedImageCache?.scan()
            dirsRef.deleteOldParseErrorFiles()
        }
    }

    /// 剥离站点活动 HTML（#eventpane）中的标签，取简洁提示文案
    private nonisolated static func plainEventText(from html: String) -> String {
        html.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func spiderEnvironment(settings: EhSettings, directories: AppDirectories, database: EhDatabase,
                                  http: EhHTTPClient, imageCache: ImageDiskCache?) -> SpiderEnvironment {
        var env = SpiderEnvironment(
            site: settings.gallerySite,
            provider: DefaultGalleryPageProvider(client: http, site: settings.gallerySite, fixThumbUrl: settings.fixThumbUrl),
            directories: directories, database: database,
            downloadRoot: directories.downloadDir(hidden: settings.hideDownloadFiles),
            settings: settings,
            imageCache: imageCache
        )
        // 页失败原因、限流暂停、补下轮次写入下载日志
        env.diagnostics = { DownloadLog.write($0) }
        return env
    }

    // MARK: 隐私存储与伴生元数据

    /// 下载内容当前是否在“文件”App 中隐藏（位于 Application Support 私有存储）
    var isDownloadHidden: Bool {
        setting(\.hideDownloadFiles)
    }

    /// 当前生效的下载根目录（隐藏→Application Support/download，可见→Documents/download）
    var activeDownloadDir: URL? {
        directories.downloadDir(hidden: settings.hideDownloadFiles)
    }

    /// 供非主线程服务动态读取最新下载根目录（隐私切换后会同步更新）
    nonisolated func currentDownloadDirSnapshot() -> URL? {
        activeDownloadDirBox.value
    }

    func beginStorageOperation() {
        storageOperationCount += 1
    }

    func endStorageOperation() {
        storageOperationCount = max(0, storageOperationCount - 1)
    }

    /// 当前生效的导入压缩包目录
    var activeArchiveDir: URL? {
        directories.archiveDir(hidden: settings.hideDownloadFiles)
    }

    /// 是否在下载页顶部显示“迁入私有存储”提示条（老版本升级后有旧下载且尚未隐藏/关闭）
    var shouldShowStoragePrivacyBanner: Bool {
        !isDownloadHidden && !setting(\.hideStorageBannerDismissed) && !downloads.order.isEmpty
    }

    /// 切换“在‘文件’中隐藏下载”并安全搬迁下载目录与导入压缩包
    @discardableResult
    func setDownloadFilesHidden(_ hidden: Bool) async throws -> DownloadStorageMigrator.MigrationResult {
        guard settings.hideDownloadFiles != hidden else { return DownloadStorageMigrator.MigrationResult() }
        guard startupError == nil else { throw DownloadStorageMigrator.MigrationError.unavailable }
        guard !isMigratingDownloads, !isStorageBusy, !TransferViewModel.shared.isActive else {
            throw DownloadStorageMigrator.MigrationError.busy
        }
        isMigratingDownloads = true
        migratingDownloadsFlag.value = true
        defer {
            isMigratingDownloads = false
            migratingDownloadsFlag.value = false
        }
        let archiveBusy = await archiver.hasRunningTasks
        guard !archiveBusy, !downloads.hasActiveDownloads, !downloads.isImporting,
              !isStorageBusy, !TransferViewModel.shared.isActive else {
            throw DownloadStorageMigrator.MigrationError.busy
        }
        let dirs = directories
        let db = database
        let result = try await Task.detached(priority: .userInitiated) {
            try DownloadStorageMigrator.migrate(directories: dirs, database: db, toHidden: hidden)
        }.value
        guard result.skippedConflicts == 0 else {
            throw DownloadStorageMigrator.MigrationError.conflicts(result.skippedConflicts)
        }
        settings.hideDownloadFiles = hidden
        if hidden { settings.hideStorageBannerDismissed = true }
        let newRoot = directories.downloadDir(hidden: hidden)
        downloads.location.root = newRoot
        activeDownloadDirBox.value = newRoot
        downloads.reloadFromDatabase()
        settingsDidChange()
        return result
    }

    /// 在后台为指定画廊同步落盘 `ComicInfo.xml` 与 `eh-metadata.json`（含中文标签）
    func syncSidecarMetadata(for gids: [Int64]) {
        guard !gids.isEmpty, !isMigratingDownloads else { return }
        let items: [(DownloadInfo, URL)] = gids.compactMap { gid in
            guard let info = downloads.downloadInfo(gid),
                  !DownloadManager.isLocalArchive(info),
                  let dir = downloads.downloadDirectory(for: gid) else { return nil }
            return (info, dir)
        }
        guard !items.isEmpty else { return }
        let db = database
        let site = settings.gallerySite
        let preferJpn = settings.showJpnTitle
        let translation = tagTranslation
        let migratingRef = migratingDownloadsFlag
        Task.detached(priority: .utility) {
            let tagRows = (try? db.galleryTags(gids: items.map(\.0.gid))) ?? []
            let tagsByGid = Dictionary(tagRows.map { ($0.gid, $0) }, uniquingKeysWith: { _, b in b })
            for (info, dir) in items {
                guard !migratingRef.value else { return }
                guard FileManager.default.fileExists(atPath: dir.path) else { continue }
                _ = try? GalleryMetadataWriter.write(
                    info: info,
                    tags: tagsByGid[info.gid],
                    pages: info.total > 0 ? info.total : nil,
                    to: dir,
                    site: site,
                    preferJapanese: preferJpn,
                    translation: translation
                )
            }
        }
    }

    /// 在后台为指定已下载画廊落盘封面 `.thumb`（优先取 Nuke 磁盘缓存，缺失时按需拉取远端封面 URL，绝不用正文首图兜底）
    func syncDownloadThumbnails(for gids: [Int64], fetchIfUncached: Bool = true) {
        guard !gids.isEmpty, !isMigratingDownloads else { return }
        let items: [(String, URL)] = gids.compactMap { gid in
            guard let info = downloads.downloadInfo(gid),
                  !DownloadManager.isLocalArchive(info),
                  info.thumb != DownloadManager.localThumb,
                  let thumb = info.thumb, !thumb.isEmpty,
                  let url = URL(string: thumb), !url.isFileURL,
                  let dir = downloads.downloadDirectory(for: gid) else { return nil }
            return (thumb, dir)
        }
        guard !items.isEmpty else { return }
        let http = http
        let referer = settings.gallerySite.referer
        let migratingRef = migratingDownloadsFlag
        Task.detached(priority: .utility) {
            for (thumb, dir) in items {
                guard !migratingRef.value else { return }
                guard !DownloadThumbStore.hasValidThumb(in: dir) else { continue }
                let target = DownloadThumbStore.thumbURL(in: dir)
                if let cached = AppImagePipeline.cachedImageData(for: thumb),
                   DownloadThumbStore.writeIfValid(cached, to: target) {
                    continue
                }
                guard fetchIfUncached, !UserDefaults.standard.bool(forKey: "EHDisableImages") else { continue }
                if let data = try? await http.fetchData(thumb, referer: referer) {
                    guard !migratingRef.value else { return }
                    DownloadThumbStore.writeIfValid(data, to: target)
                }
            }
        }
    }

    /// 启动时只枚举一次根目录。后台同步缺失的封面与伴生元数据，不发网络请求。
    private func syncMissingDownloadFilesInBackground() {
        guard !isMigratingDownloads, !downloads.order.isEmpty, let root = downloads.location.root else { return }
        let db = database
        let infos = downloads.infos
        let site = settings.gallerySite
        let preferJpn = settings.showJpnTitle
        let translation = tagTranslation
        let migrating = migratingDownloadsFlag
        Task.detached(priority: .background) {
            guard let dirs = try? DownloadDirectoryIndex(root: root, database: db) else { return }
            var missing: [(DownloadInfo, URL)] = []
            for info in infos.values {
                guard !migrating.value, !Task.isCancelled else { return }
                guard !DownloadManager.isLocalArchive(info), let dir = try? dirs.directory(for: info.gid) else { continue }
                if let thumb = info.thumb, !thumb.isEmpty, thumb != DownloadManager.localThumb,
                   let url = URL(string: thumb), !url.isFileURL, !DownloadThumbStore.hasValidThumb(in: dir),
                   let cached = AppImagePipeline.cachedImageData(for: thumb) {
                    DownloadThumbStore.writeIfValid(cached, to: DownloadThumbStore.thumbURL(in: dir))
                }
                if info.state == DownloadInfo.stateFinish, !GalleryMetadataWriter.hasSidecarMetadata(in: dir) {
                    missing.append((info, dir))
                }
            }
            guard !missing.isEmpty else { return }
            let tagRows = (try? db.galleryTags(gids: missing.map(\.0.gid))) ?? []
            let tagsByGid = Dictionary(tagRows.map { ($0.gid, $0) }, uniquingKeysWith: { _, b in b })
            for (info, dir) in missing {
                guard !migrating.value, !Task.isCancelled, FileManager.default.fileExists(atPath: dir.path) else { continue }
                _ = try? GalleryMetadataWriter.write(
                    info: info,
                    tags: tagsByGid[info.gid],
                    pages: info.total > 0 ? info.total : nil,
                    to: dir,
                    site: site,
                    preferJapanese: preferJpn,
                    translation: translation
                )
            }
        }
    }

    /// 对指定下载项执行一次性元数据自愈（通过 gdata 补齐缺失的标题/封面/分类/评分/标签，不消耗图片配额）。
    func repairDownloadMetadata(
        for gids: [Int64],
        batchDelay: Duration = .milliseconds(300),
        retryBaseDelay: Duration = .milliseconds(500)
    ) async {
        guard startupError == nil, !isMigratingDownloads else { return }
        let targets: [GalleryInfo] = gids.compactMap { gid in
            guard !metadataRepairInFlight.contains(gid),
                  let info = downloads.downloadInfo(gid),
                  !DownloadDisplay.isLocal(info),
                  let token = info.token, !token.isEmpty,
                  DownloadManager.hasIncompleteMetadata(info) else { return nil }
            return GalleryInfo(gid: gid, token: token)
        }
        guard !targets.isEmpty else { return }
        let targetGids = targets.map(\.gid)
        metadataRepairInFlight.formUnion(targetGids)
        defer { metadataRepairInFlight.subtract(targetGids) }

        let filled = await api.fillGalleryListByApiBestEffort(
            targets, referer: site.referer, batchDelay: batchDelay, retryBaseDelay: retryBaseDelay
        )
        let populated = filled.filter { DownloadManager.hasPopulatedMetadata($0) }
        guard !populated.isEmpty else { return }

        var repairedGids: [Int64] = []
        var tagRows: [GalleryTags] = []
        for gi in populated {
            if downloads.repairMetadataIfNeeded(from: gi) {
                repairedGids.append(gi.gid)
            }
            if let tags = gi.simpleTags, !tags.isEmpty {
                tagRows.append(GalleryTags(gid: gi.gid, namespacedTags: tags))
            }
        }
        if !tagRows.isEmpty {
            let db = database
            await Task.detached(priority: .utility) {
                for row in tagRows { try? db.saveGalleryTags(row) }
            }.value
            downloadTags.refresh(self)
        }
        if !repairedGids.isEmpty {
            syncDownloadThumbnails(for: repairedGids)
            syncSidecarMetadata(for: repairedGids)
        }
    }

    /// 全量补齐缺失 Tag 与残缺基础元数据（经 gdata，零图片配额）并为所有已有画廊目录重新落盘最新 `ComicInfo.xml` 与 `eh-metadata.json`
    func backfillAllDownloadMetadata(
        onProgress: @escaping @MainActor @Sendable (Int, Int) -> Void = { _, _ in },
        gdataBatchDelay: Duration = .milliseconds(300),
        gdataRetryBaseDelay: Duration = .milliseconds(500)
    ) async -> (written: Int, failed: Int) {
        guard !isMigratingDownloads else { return (0, 0) }
        beginStorageOperation()
        defer { endStorageOperation() }
        let initialInfos = downloads.allInfoList
        // 1. 通过 gdata 补齐尚未缓存标签或基础元数据残缺的非本地画廊（不消耗图片配额）
        let ehInfos = initialInfos.filter { !DownloadDisplay.isLocal($0) && !($0.token ?? "").isEmpty }
        let cachedGids = Set(((try? database.galleryTags(gids: ehInfos.map(\.gid))) ?? []).map(\.gid))
        let needGdataInfos = ehInfos.filter { !cachedGids.contains($0.gid) || DownloadManager.hasIncompleteMetadata($0) }
        if !needGdataInfos.isEmpty {
            let targets = needGdataInfos.map { GalleryInfo(gid: $0.gid, token: $0.token ?? "") }
            let filled = await api.fillGalleryListByApiBestEffort(
                targets, referer: site.referer,
                batchDelay: gdataBatchDelay, retryBaseDelay: gdataRetryBaseDelay
            )
            let populated = filled.filter { DownloadManager.hasPopulatedMetadata($0) }
            for gi in populated {
                _ = downloads.repairMetadataIfNeeded(from: gi)
            }
            let rows = populated.compactMap { gi -> GalleryTags? in
                guard let tags = gi.simpleTags, !tags.isEmpty else { return nil }
                return GalleryTags(gid: gi.gid, namespacedTags: tags)
            }
            if !rows.isEmpty {
                let db = database
                await Task.detached(priority: .utility) {
                    for row in rows { try? db.saveGalleryTags(row) }
                }.value
            }
            downloadTags.refresh(self)
        }

        // 2. 使用最新修复后的下载记录，为所有存在本地目录的画廊写入最新 ComicInfo.xml + eh-metadata.json（含中文标签）
        let allInfos = downloads.allInfoList
        let targets: [(DownloadInfo, URL)] = allInfos.compactMap { info in
            guard !DownloadManager.isLocalArchive(info),
                  let dir = downloads.downloadDirectory(for: info.gid) else { return nil }
            return (info, dir)
        }
        let total = targets.count
        guard total > 0 else { return (0, 0) }
        onProgress(0, total)

        let db = database
        let http = http
        let currentSite = settings.gallerySite
        let preferJpn = settings.showJpnTitle
        let translation = tagTranslation
        let migratingRef = migratingDownloadsFlag

        return await Task.detached(priority: .userInitiated) {
            let tagRows = (try? db.galleryTags(gids: targets.map(\.0.gid))) ?? []
            let tagsByGid = Dictionary(tagRows.map { ($0.gid, $0) }, uniquingKeysWith: { _, b in b })
            var written = 0
            var failed = 0
            for (idx, (info, dir)) in targets.enumerated() {
                guard !migratingRef.value else { break }
                guard FileManager.default.fileExists(atPath: dir.path) else {
                    failed += 1
                    await onProgress(idx + 1, total)
                    continue
                }
                do {
                    _ = try GalleryMetadataWriter.write(
                        info: info,
                        tags: tagsByGid[info.gid],
                        pages: info.total > 0 ? info.total : nil,
                        to: dir,
                        site: currentSite,
                        preferJapanese: preferJpn,
                        translation: translation
                    )
                    written += 1
                } catch {
                    failed += 1
                }
                // 顺手补齐缺失的封面 .thumb（优先取缓存，其次联网拉取远端封面 URL，不消耗图片配额）
                if !migratingRef.value,
                   info.thumb != DownloadManager.localThumb,
                   let thumb = info.thumb, !thumb.isEmpty,
                   let thumbRemote = URL(string: thumb), !thumbRemote.isFileURL,
                   !DownloadThumbStore.hasValidThumb(in: dir) {
                    let target = DownloadThumbStore.thumbURL(in: dir)
                    if let cached = AppImagePipeline.cachedImageData(for: thumb) {
                        DownloadThumbStore.writeIfValid(cached, to: target)
                    } else if !UserDefaults.standard.bool(forKey: "EHDisableImages"),
                              let data = try? await http.fetchData(thumb, referer: currentSite.referer),
                              !migratingRef.value {
                        DownloadThumbStore.writeIfValid(data, to: target)
                    }
                }
                let done = idx + 1
                await onProgress(done, total)
            }
            return (written, failed)
        }.value
    }

    // MARK: 设置

    static func networkConfig(from s: EhSettings) -> EhNetworkConfig {
        var c = EhNetworkConfig()
        c.site = s.gallerySite
        c.domainFronting = s.domainFronting
        c.builtInHosts = s.builtInHosts
        c.builtInExHosts = s.builtExHosts
        c.dnsOverHttps = s.doH
        c.proxyType = EhProxyType(rawValue: s.proxyType.rawValue) ?? .system
        c.proxyHost = s.proxyIp
        c.proxyPort = s.proxyPort
        c.userHosts = CustomHostsStore.table
        return c
    }

    /// 设置改变后调用；`network` 为 true 时重建网络配置
    func settingsDidChange(network: Bool = false) {
        settingsRevision &+= 1
        database.maxHistoryCount = settings.historyInfoSize
        downloads.downloadOrderAsc = settings.downloadOrderAsc
        downloads.location.preferJapaneseTitle = settings.showJpnTitle
        if let cache = imageCache {
            let newLimit = ImageDiskCache.bytes(forMB: settings.readCacheSize)
            if cache.limit != newLimit {
                Task.detached(priority: .utility) { cache.limit = newLimit }
            }
        }
        if network {
            let config = Self.networkConfig(from: settings)
            Task { await http.updateConfig(config) }
        }
        // 站点、线程数、预加载等变化需要更新加载器环境（复用同一 imageCache，不触发扫盘）
        let env = Self.spiderEnvironment(settings: settings, directories: directories, database: database,
                                         http: http, imageCache: imageCache)
        Task { await loaderRegistry.updateEnvironment { $0 = env } }
    }

    /// 为 EhSettings 的属性生成 SwiftUI Binding
    func binding<T>(_ keyPath: ReferenceWritableKeyPath<EhSettings, T>, network: Bool = false) -> Binding<T> {
        Binding(
            get: { _ = self.settingsRevision; return self.settings[keyPath: keyPath] },
            set: { self.settings[keyPath: keyPath] = $0; self.settingsDidChange(network: network) }
        )
    }

    /// 读取设置并登记依赖（视图中读取设置时用它，以便设置变更后刷新）
    func setting<T>(_ keyPath: KeyPath<EhSettings, T>) -> T {
        _ = settingsRevision
        return settings[keyPath: keyPath]
    }

    // MARK: 账号

    /// 登录、退出或重新登录后，使旧的资料、收藏和订阅请求失效。
    private(set) var accountSession = UUID()

    func refreshSignInState() {
        profileFetchTask?.cancel()
        profileFetchTask = nil
        accountSession = UUID()
        displayName = nil
        avatarURL = nil
        settings.displayName = nil
        settings.avatar = nil
        // 换号或退出登录统一清空账号相关缓存，防止 A→B 直切换残留旧号收藏夹/评分/评论态
        settings.favCat = (0..<10).map { "Favorites \($0)" }
        settings.favCount = Array(repeating: 0, count: 10)
        settings.favCloudCount = 0
        galleryPatches = galleryPatches.compactMapValues { patch in
            patch.favoriteSlot == -1 ? GalleryPatch(favoriteSlot: -1, favoriteName: .some(nil)) : nil
        }
        if !commentUpdates.isEmpty {
            commentUpdates.removeAll()
            commentUpdatesRevision &+= 1
        }
        isSignedIn = cookieStore.hasSignedIn
        settings.isLogin = isSignedIn
        if !isSignedIn, settings.gallerySite == .ex {
            settings.gallerySite = .e
        }
        settingsDidChange()
    }

    func startProfileFetch() {
        profileFetchTask?.cancel()
        profileFetchTask = Task { [weak self] in
            guard let self else { return }
            _ = await self.fetchProfile()
        }
    }

    func isCurrentSession(_ session: UUID, memberID: String?) -> Bool {
        !Task.isCancelled && session == accountSession && isSignedIn && cookieStore.hasSignedIn
            && cookieStore.identityCookies().memberId == memberID
    }

    /// 登录后获取昵称与头像；成功更新时返回 true
    @discardableResult
    func fetchProfile() async -> Bool {
        guard isSignedIn, cookieStore.hasSignedIn else { return false }
        let session = accountSession
        let memberID = cookieStore.identityCookies().memberId
        func isCurrent() -> Bool {
            isCurrentSession(session, memberID: memberID)
        }

        var profile = try? await api.getProfile()
        guard isCurrent() else { return false }
        if profile?.displayName?.isEmpty ?? true {
            await webSignOutTask?.value
            guard isCurrent() else { return false }
            // 论坛开启 Cloudflare 人机验证时普通请求会被拦截，改用 WebView 读取（对应 Android GetProfileScene）
            if let web = await WebProfileFetcher.fetch(cookies: cookieStore.exportHTTPCookies()) {
                profile = web
            }
        }
        guard isCurrent(), let profile, let name = profile.displayName, !name.isEmpty else { return false }
        displayName = name
        settings.displayName = name
        if let avatar = profile.avatar, !avatar.isEmpty {
            avatarURL = avatar
            settings.avatar = avatar
        }
        return true
    }

    func signOut() {
        profileFetchTask?.cancel()
        profileFetchTask = nil
        cookieStore.signOut()
        webSignOutTask = Task { await WebSiteData.clearEhCookies() }
        settings.needSignIn = true
        refreshSignInState()
    }

    // MARK: 跨页面状态同步

    func recordFavoriteChange(gid: Int64, slot: Int, name: String?) {
        var p = galleryPatches[gid] ?? GalleryPatch()
        p.favoriteSlot = slot
        p.favoriteName = .some(name)
        galleryPatches[gid] = p
    }

    func recordRatingChange(gid: Int64, rating: Float, rated: Bool) {
        var p = galleryPatches[gid] ?? GalleryPatch()
        p.rating = rating
        p.rated = rated
        galleryPatches[gid] = p
    }

    func recordCommentsChange(gid: Int64, comments: GalleryCommentList) {
        commentUpdates[gid] = comments
        commentUpdatesRevision &+= 1
    }

    /// 合并运行时状态补丁后的画廊信息（供列表行、网格、长按菜单保持最新收藏与评分状态）
    func resolved(_ info: GalleryInfo) -> GalleryInfo {
        var result = info
        if let p = galleryPatches[info.gid] {
            if let slot = p.favoriteSlot { result.favoriteSlot = slot }
            if let name = p.favoriteName { result.favoriteName = name }
            if let rating = p.rating { result.rating = rating }
            if let rated = p.rated { result.rated = rated }
        }
        if !isSignedIn {
            if result.favoriteSlot >= 0 {
                result.favoriteSlot = -2
                result.favoriteName = nil
            }
            result.rated = false
        }
        return result
    }

    // MARK: 标签翻译

    @discardableResult
    func loadTagTranslation() async -> Bool {
        if let t = await tagUpdater.instance() {
            tagTranslation = t
        }
        if let t = await tagUpdater.update() {
            tagTranslation = t
        }
        return await tagUpdater.lastUpdateSucceeded
    }

    /// 根据设置返回 tag 的显示文本
    func displayTag(_ tag: String, namespace: String? = nil) -> String {
        guard setting(\.showTagTranslations), let t = tagTranslation else { return tag }
        let key: String
        if let namespace, var prefix = TagTranslation.namespaceToPrefix(namespace) {
            if !prefix.isEmpty, !prefix.hasSuffix(":") { prefix += ":" }
            key = prefix + tag
        } else {
            key = tag
        }
        return t.getTranslation(key) ?? t.getTranslation(tag) ?? tag
    }

    /// 命名空间（tag 分组名）的显示文本，如 female -> 女性
    func displayNamespace(_ namespace: String) -> String {
        guard setting(\.showTagTranslations), let t = tagTranslation else { return namespace }
        return t.getTranslation("n:" + namespace) ?? namespace
    }

    /// 适合当前设置的画廊标题
    func title(of info: GalleryInfo) -> String {
        info.suitableTitle(preferJapanese: setting(\.showJpnTitle))
    }
}

/// 各 NavigationStack 共享的路由（由各 Tab 自己持有 path，这里只放全局跳转请求）
@MainActor @Observable
final class Router {
    /// 外部链接打开的画廊，由根视图监听并展示
    var pendingRoute: Route?
    /// 标签栏直接绑定路由中的选择，冷启动或恢复场景时无需转交给视图的临时状态。
    var selectedTab: RootView.AppTab = RootView.AppTab(debugName: UserDefaults.standard.string(forKey: "EHInitialTab")) ?? .browse
    /// 冷启动或解锁期间保留通知点击，待根视图可以跳转时清空。
    var pendingDownloadNotification = false

    /// 仅用户重复点选标签栏时返回根页面。外部路由自行决定是否重置导航栈。
    var tabSelection: RootView.AppTab {
        get { selectedTab }
        set {
            if selectedTab == newValue {
                requestPopToRoot(newValue)
            } else {
                selectedTab = newValue
            }
        }
    }
    /// 重复点击当前标签页时，通知对应 Tab 退回根视图
    private(set) var popToRootTab: RootView.AppTab?
    private(set) var popToRootTick = 0
    /// 外部路由触发时通知收起当前展示中的 Sheet
    var dismissSheetsTick = 0

    func requestPopToRoot(_ tab: RootView.AppTab) {
        popToRootTab = tab
        popToRootTick &+= 1
    }
}

extension AppModel {
    /// 切换到“下载”标签页（会关闭阅读器）
    func showDownloads() {
        readerRequest = nil
        router.selectedTab = .downloads
    }

    /// 下载通知等到场景活跃且应用解锁后再执行，避免冷启动、后台恢复或阅读器挡住下载列表。
    func openPendingDownloadNotification(isActive: Bool) {
        lock.enforceGracePeriodIfNeeded()
        guard router.pendingDownloadNotification, isActive, !lock.isLocked else { return }
        router.pendingDownloadNotification = false
        router.pendingRoute = nil
        router.dismissSheetsTick &+= 1
        router.requestPopToRoot(.downloads)
        showDownloads()
    }
}

/// 线程安全布尔标记（供后台图片加载器查询下载目录是否正在迁移）
private final class LockedBool: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = false

    var value: Bool {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}

/// 线程安全值容器（供跨线程快照读取最新存储路径等状态）
private final class LockedValue<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T

    init(_ value: T) {
        _value = value
    }

    var value: T {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}
