import Foundation
import EhCore
import EhStorage
import EhSpider

/// 扫描下载目录时发现的未入库画廊目录（待用户确认恢复或清理）。
struct UncataloguedDownload: Identifiable, Sendable, Hashable {
    var id: Int64 { gid }
    let gid: Int64
    let token: String
    let dirname: String
    let dirURL: URL
    let sidecar: GallerySidecarMetadata?
    let comicInfo: ComicInfo?
    let pages: Int
    let finished: Int
    let missing: [Int]
    let bytes: Int64
    let directoryTimestamp: Int64
    let hasThumb: Bool

    var isComplete: Bool { pages > 0 && finished == pages }

    var displayTitle: String {
        if let t = sidecar?.title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
        if let tj = sidecar?.titleJpn?.trimmingCharacters(in: .whitespacesAndNewlines), !tj.isEmpty { return tj }
        if let ct = comicInfo?.title?.trimmingCharacters(in: .whitespacesAndNewlines), !ct.isEmpty { return ct }
        return SpiderNaming.cleanTitleFromDirname(dirname, gid: gid)
    }
}

/// 「恢复下载项」预扫描结果：分离已有下载记录核对结果与未入库的孤儿目录。
struct DownloadRecoveryScan: Identifiable, Sendable {
    let id = UUID()
    let checks: [DownloadCheck]
    let uncatalogued: [UncataloguedDownload]

    var completeItems: [UncataloguedDownload] { uncatalogued.filter(\.isComplete) }
    var incompleteItems: [UncataloguedDownload] { uncatalogued.filter { !$0.isComplete } }
}

/// 下载目录维护操作。对应 Android `RestoreDownloadPreference`、`CleanRedundancyPreference`、
/// `DownloadFragment.CleanInvalidDownloadTask`
extension AppModel {
    private var downloadRoot: URL? { activeDownloadDir }

    private nonisolated static func subdirectories(of root: URL) -> [URL] {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: root,
                                                 includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                                 options: [.skipsHiddenFiles])) ?? []
        return items.filter {
            let values = try? $0.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return values?.isDirectory == true && values?.isSymbolicLink != true
        }
    }

    private nonisolated static func directoryBytes(_ dir: URL) -> Int64 {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys)) else { return 0 }
        var total: Int64 = 0
        for file in entries {
            guard let values = try? file.resourceValues(forKeys: keys),
                  values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }

    /// 预扫描下载目录：核对已有 `DOWNLOADS` 文件状态，并列出未入库的目录（区分完整目录与缺页残片），不自动入库。
    func scanDownloadRecovery() async throws -> DownloadRecoveryScan {
        guard startupError == nil, !isMigratingDownloads, !downloads.isImporting, let root = downloadRoot else {
            throw SpiderImportError.downloadLocationUnavailable
        }
        beginStorageOperation()
        defer { endStorageOperation() }
        let db = database
        let index = try await Task.detached { try DownloadDirectoryIndex(root: root, database: db) }.value
        guard root == downloadRoot, !isMigratingDownloads else { throw SpiderImportError.downloadLocationUnavailable }
        let known = Set(downloads.order)
        var checks = await downloads.checkDownloadFiles(known, archiveDirectory: activeArchiveDir, index: index)
        let (found, problems) = await Task.detached {
            var result: [UncataloguedDownload] = []
            var issues: [DownloadCheck] = []
            for dir in index.directories.values {
                var gid: Int64 = -1
                var token: String?
                var pages = 0
                let meta: (spider: SpiderInfo?, sidecar: GallerySidecarMetadata?, comicInfo: ComicInfo?)
                do {
                    meta = try DownloadManager.recoveryMetadata(in: dir)
                } catch {
                    issues.append(.init(.conflict, name: dir.lastPathComponent, detail: error.localizedDescription))
                    continue
                }
                if let si = meta.spider,
                   si.gid >= 0, let t = si.token, !t.isEmpty, t != DownloadManager.localToken {
                    gid = si.gid
                    token = t
                    pages = si.pages
                }
                if (gid < 0 || token == nil), let sidecar = meta.sidecar, sidecar.hasValidEhIdentity {
                    gid = sidecar.gid
                    token = sidecar.token
                    pages = sidecar.pages
                }
                if (gid < 0 || token == nil), let r = meta.comicInfo?.ehIdentity, r.gid >= 0, !r.token.isEmpty {
                    gid = r.gid
                    token = r.token
                    pages = meta.comicInfo?.pageCount ?? 0
                }
                let name = dir.lastPathComponent
                guard gid > 0, let token else {
                    if let prefix = name.split(separator: "-").first, let id = Int64(prefix), !known.contains(id) {
                        let reason = meta.spider?.token == DownloadManager.localToken
                            ? "本地相册需要从下载页重新导入原文件夹" : "缺少有效的画廊元数据"
                        issues.append(.init(.failed, name: name, detail: reason))
                    }
                    continue
                }
                guard !known.contains(gid) else { continue }
                let (finished, missing): (Int, [Int])
                do {
                    try index.validate(name, for: gid)
                    try DownloadManager.validateIdentity(gid: gid, token: token, spider: meta.spider,
                                                         sidecar: meta.sidecar, comic: meta.comicInfo)
                    guard (0...SpiderInfo.maxPages).contains(pages) else {
                        issues.append(.init(.failed, name: name, detail: "元数据中的总页数无效"))
                        continue
                    }
                    (finished, missing) = try DownloadManager.downloadPageSummary(in: dir, total: pages)
                } catch let error as DownloadConflict {
                    issues.append(.init(.conflict, name: name, detail: error.reason))
                    continue
                } catch {
                    issues.append(.init(.failed, name: name, detail: "读取图片失败"))
                    continue
                }
                let bytes = Self.directoryBytes(dir)
                let dirTimestamp = SpiderNaming.galleryDirectoryTimestamp(dir, fallbackTime: 0)
                let hasThumb = DownloadThumbStore.hasValidThumb(in: dir)
                result.append(UncataloguedDownload(
                    gid: gid, token: token, dirname: name, dirURL: dir.standardizedFileURL,
                    sidecar: meta.sidecar, comicInfo: meta.comicInfo, pages: pages,
                    finished: finished, missing: missing, bytes: bytes,
                    directoryTimestamp: dirTimestamp, hasThumb: hasThumb
                ))
            }
            return (result, issues)
        }.value
        checks += problems
        let groups = Dictionary(grouping: found, by: \.gid)
        let candidates = found.filter { c in
            if groups[c.gid]?.count == 1 { return true }
            checks.append(.init(.conflict, name: c.dirname, detail: "多个目录指向同一画廊，未自动选择"))
            return false
        }.sorted { a, b in
            if a.isComplete != b.isComplete { return a.isComplete }
            if a.directoryTimestamp != b.directoryTimestamp { return a.directoryTimestamp > b.directoryTimestamp }
            return a.gid > b.gid
        }
        return DownloadRecoveryScan(checks: checks, uncatalogued: candidates)
    }

    /// 恢复用户选中的未入库画廊目录：
    /// 5 级元数据合并（eh-metadata.json → 有效 gdata → HISTORY/LOCAL_FAVORITES/BOOKMARKS → ComicInfo.xml → NFC 去前缀目录名），
    /// 时间戳优先取伴生下载时间或目录文件系统时间，避免全部置顶。
    func restoreUncataloguedDownloads(
        _ selected: [UncataloguedDownload],
        gdataBatchDelay: Duration = .milliseconds(300),
        gdataRetryBaseDelay: Duration = .milliseconds(500)
    ) async throws -> [DownloadCheck] {
        guard !selected.isEmpty else { return [] }
        guard startupError == nil, !isMigratingDownloads, !downloads.isImporting, let root = downloadRoot else {
            throw SpiderImportError.downloadLocationUnavailable
        }
        beginStorageOperation()
        defer { endStorageOperation() }

        // 仅对本地伴生元数据缺失标题、分类、标签或本地封面的条目联网补全
        let needApi = selected.filter { c in
            guard let sidecar = c.sidecar, sidecar.gid == c.gid, sidecar.token == c.token else { return true }
            return (sidecar.title?.isEmpty ?? true)
                || sidecar.tags.isEmpty
                || sidecar.category == EhCategory.unknown.rawValue
                || !c.hasThumb
        }
        let placeholders = needApi.map { GalleryInfo(gid: $0.gid, token: $0.token) }
        let filled = placeholders.isEmpty
            ? []
            : await api.fillGalleryListByApiBestEffort(
                placeholders, referer: site.referer,
                batchDelay: gdataBatchDelay, retryBaseDelay: gdataRetryBaseDelay
            )
        // 严格过滤出真实补全成功的条目，避免失败批次的空占位覆盖本地兜底源
        let byGid = Dictionary(
            filled.filter { DownloadManager.hasPopulatedMetadata($0) }.map { ($0.gid, $0) },
            uniquingKeysWith: { a, _ in a }
        )
        let db = database
        let selectedGids = selected.map(\.gid)
        let localByGid = await Task.detached(priority: .utility) {
            (try? db.fallbackGalleryInfos(gids: selectedGids)) ?? [:]
        }.value

        func mergeMissing(_ target: inout GalleryInfo, from source: GalleryInfo) {
            if target.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true,
               let t = source.title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                target.title = t
            }
            if target.titleJpn?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true,
               let tj = source.titleJpn?.trimmingCharacters(in: .whitespacesAndNewlines), !tj.isEmpty {
                target.titleJpn = tj
            }
            if target.thumb?.isEmpty ?? true, let th = source.thumb, !th.isEmpty { target.thumb = th }
            if target.category == .unknown, source.category != .unknown { target.category = source.category }
            if target.posted?.isEmpty ?? true, let p = source.posted, !p.isEmpty { target.posted = p }
            if target.uploader?.isEmpty ?? true, let u = source.uploader, !u.isEmpty { target.uploader = u }
            if target.rating <= 0, source.rating > 0 { target.rating = source.rating }
            if target.simpleLanguage?.isEmpty ?? true, let l = source.simpleLanguage, !l.isEmpty {
                target.simpleLanguage = l
            }
            if target.simpleTags?.isEmpty ?? true, let tags = source.simpleTags, !tags.isEmpty {
                target.simpleTags = tags
            }
        }

        var checks: [DownloadCheck] = []
        var restoredGids: [Int64] = []
        var sidecarGids: [Int64] = []
        for c in selected {
            var info = GalleryInfo(gid: c.gid, token: c.token)
            if let sidecar = c.sidecar, sidecar.gid == c.gid, sidecar.token == c.token {
                mergeMissing(&info, from: sidecar.toGalleryInfo())
            }
            if let remote = byGid[c.gid] {
                mergeMissing(&info, from: remote)
            }
            if let local = localByGid[c.gid] {
                mergeMissing(&info, from: local)
            }
            if let comic = c.comicInfo {
                let comicInfo = GalleryInfo(
                    gid: c.gid,
                    token: c.token,
                    title: comic.title,
                    titleJpn: comic.localizedSeries,
                    category: comic.inferredCategory ?? .unknown,
                    posted: comic.formattedDate,
                    uploader: comic.writer ?? comic.publisher,
                    rating: comic.communityRating ?? 0
                )
                mergeMissing(&info, from: comicInfo)
            }
            if info.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
                info.title = SpiderNaming.cleanTitleFromDirname(c.dirname, gid: c.gid)
            }
            if info.simpleLanguage == nil { info.generateSimpleLanguage() }

            let restoredLabel = c.sidecar?.downloadLabel
            guard !downloads.containDownloadInfo(c.gid), downloadRoot == root, !isMigratingDownloads else {
                checks.append(.init(.conflict, name: c.dirname, detail: "下载列表或存储位置已变化"))
                continue
            }
            let sidecarTime = c.sidecar?.downloadTime ?? 0
            let restoredTime: Int64
            if sidecarTime > 0 {
                restoredTime = sidecarTime
            } else if c.directoryTimestamp > 0 {
                restoredTime = c.directoryTimestamp
            } else {
                restoredTime = EhDatabase.currentTimeMillis()
            }
            var item = DownloadInfo(info, state: c.isComplete ? DownloadInfo.stateFinish : DownloadInfo.stateNone,
                                    time: restoredTime, label: restoredLabel)
            item.total = max(0, c.pages)
            item.downloaded = c.finished
            item.finished = c.finished
            item.legacy = max(0, item.total - c.finished)
            do { try downloads.registerDirectory(item, dirname: c.dirname) }
            catch {
                checks.append(.init(.failed, name: c.dirname, detail: "保存下载记录失败"))
                continue
            }
            let sidecarTags = c.sidecar?.namespacedTags ?? []
            let remoteTags = byGid[c.gid]?.simpleTags ?? []
            let comicTags = c.comicInfo?.extractNamespacedTags() ?? []
            let resolvedTags = !sidecarTags.isEmpty ? sidecarTags : (!remoteTags.isEmpty ? remoteTags : comicTags)
            if !resolvedTags.isEmpty {
                do { try database.saveGalleryTags(GalleryTags(gid: c.gid, namespacedTags: resolvedTags)) }
                catch {
                    checks.append(.init(.failed, name: c.dirname, detail: "已恢复图片，保存标签失败"))
                    continue
                }
            }
            restoredGids.append(c.gid)
            if c.isComplete, c.sidecar == nil {
                sidecarGids.append(c.gid)
            }
            checks.append(.init(item, success: .added, missingPages: c.missing))
        }
        downloadTags.refresh(self)
        if !restoredGids.isEmpty {
            syncDownloadThumbnails(for: restoredGids)
        }
        if !sidecarGids.isEmpty {
            syncSidecarMetadata(for: sidecarGids)
        }
        return checks
    }

    /// 清理用户在恢复确认页中未勾选的残留目录（仅删除确认未入库、身份有效且不含未知文件的画廊目录，并同步删除其 `DOWNLOAD_DIRNAME`）。
    func cleanUncataloguedDownloads(_ items: [UncataloguedDownload]) async throws -> Int {
        guard !items.isEmpty else { return 0 }
        guard startupError == nil, !isMigratingDownloads, !downloads.isImporting, let root = downloadRoot else {
            throw SpiderImportError.downloadLocationUnavailable
        }
        beginStorageOperation()
        defer { endStorageOperation() }
        let db = database
        let known = Set(downloads.order)
        return try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let names = try db.referencedDownloadDirectories()
            let metadata: Set<String> = [
                SpiderNaming.spiderInfoFilename, GallerySidecarMetadata.filename,
                ComicInfo.filename, DownloadManager.thumbFilename, ".DS_Store",
            ]
            let fileKeys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
            var removed = 0
            for item in items {
                guard !known.contains(item.gid) else { continue }
                let url = root.appendingPathComponent(item.dirname, isDirectory: true)
                guard url.standardizedFileURL == item.dirURL.standardizedFileURL,
                      !names.contains(item.dirname),
                      try !db.containDownloadInfo(gid: item.gid) else { continue }
                let dirValues = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard dirValues?.isDirectory == true, dirValues?.isSymbolicLink != true else { continue }
                guard (try? DownloadManager.checkedDirectory(url, gid: item.gid, token: item.token)) != nil else { continue }
                guard let files = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(fileKeys)) else { continue }
                let allSafe = files.allSatisfy { file in
                    guard let values = try? file.resourceValues(forKeys: fileKeys),
                          values.isRegularFile == true, values.isSymbolicLink != true else { return false }
                    let name = file.lastPathComponent
                    return metadata.contains(name)
                        || SpiderNaming.imageIndex(fromFilename: name) != nil
                        || name.hasPrefix(".tmp-") || name.hasSuffix(".tmp")
                }
                guard allSafe else { continue }
                try fm.removeItem(at: url)
                try? db.removeDownloadDirname(gid: item.gid)
                removed += 1
            }
            return removed
        }.value
    }

    /// 便捷入口：扫描并恢复全部未入库目录（用于离线集成测试与无交互恢复场景）。
    func restoreDownloadItems() async throws -> [DownloadCheck] {
        let scan = try await scanDownloadRecovery()
        guard !scan.uncatalogued.isEmpty else { return scan.checks }
        let restored = try await restoreUncataloguedDownloads(scan.uncatalogued)
        return scan.checks + restored
    }

    func redundantDownloads() async throws -> [RedundantDownload] {
        guard startupError == nil, !isMigratingDownloads, let root = downloadRoot else {
            throw SpiderImportError.downloadLocationUnavailable
        }
        let db = database
        let known = Set(downloads.order)
        return try await Task.detached {
            try RedundantDownload.candidates(in: root, database: db, excluding: known)
        }.value
    }

    func orphanDownloadDirnameCount() async throws -> Int {
        guard startupError == nil, !isMigratingDownloads else {
            throw SpiderImportError.downloadLocationUnavailable
        }
        let db = database
        let known = Set(downloads.order)
        return try await Task.detached {
            try RedundantDownload.orphanDirnameCount(database: db, excluding: known)
        }.value
    }

    func cleanRedundantDownloads(
        _ approved: [RedundantDownload],
        cleanOrphanDirnames: Bool = true
    ) async throws -> (directories: Int, mappings: Int) {
        guard startupError == nil, !isMigratingDownloads, !downloads.isImporting, let root = downloadRoot else {
            throw SpiderImportError.downloadLocationUnavailable
        }
        beginStorageOperation()
        defer { endStorageOperation() }
        let db = database
        let known = Set(downloads.order)
        return try await Task.detached {
            let dirs = approved.isEmpty
                ? 0
                : try RedundantDownload.remove(approved, in: root, database: db, excluding: known)
            let mappings = cleanOrphanDirnames
                ? try RedundantDownload.cleanOrphanDirnames(database: db, excluding: known)
                : 0
            return (dirs, mappings)
        }.value
    }

    /// 清理空目录和明确缺页的下载。跳过活动任务、本地导入相册、重复页及无法核对的图片，保留附属文件。
    func cleanInvalidDownloads() async -> (count: Int, logs: [String]) {
        guard startupError == nil, !isMigratingDownloads, !downloads.isImporting,
              !TransferViewModel.shared.isActive, !(await archiver.hasRunningTasks),
              let root = downloadRoot,
              (try? database.allDownloadInfo()) != nil else { return (0, []) }
        beginStorageOperation()
        defer { endStorageOperation() }
        let db = database
        let infos = downloads.infos
        let activeGids = Set([downloads.currentGid].compactMap { $0 } + downloads.waitList)
        let activeDirnames: Set<String> = Set(activeGids.compactMap { downloads.location.findDownloadDirname(gid: $0) })
        let result: (Int, [String], [Int64]) = await Task.detached {
            let fm = FileManager.default
            let index = try? DownloadDirectoryIndex(root: root, database: db)
            func isMappedDirectory(_ dir: URL, for gid: Int64) -> Bool {
                guard let index else { return true }
                guard let mapped = try? index.directory(for: gid) else { return true }
                return mapped.standardizedFileURL == dir.standardizedFileURL
            }
            var invalid = 0
            var logs: [String] = []
            var resetGids: [Int64] = []
            for dir in Self.subdirectories(of: root) {
                let name = dir.lastPathComponent
                let dirGid = Int64(name.split(separator: "-").first ?? "")
                if activeDirnames.contains(name) || (dirGid.map { activeGids.contains($0) } ?? false) {
                    continue
                }
                if let dirGid, let info = infos[dirGid], DownloadManager.isLocalOnly(info) {
                    continue
                }
                guard let sub = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
                if sub.isEmpty {
                    logs.append("空目录：\(name)")
                    invalid += 1
                    try? fm.removeItem(at: dir)
                    if let dirGid {
                        if infos[dirGid] == nil {
                            try? db.removeDownloadDirname(gid: dirGid)
                        } else if isMappedDirectory(dir, for: dirGid) {
                            resetGids.append(dirGid)
                        }
                    }
                    continue
                }
                let siURL = dir.appendingPathComponent(SpiderNaming.spiderInfoFilename)
                guard fm.fileExists(atPath: siURL.path) else {
                    logs.append("缺少 .ehviewer：\(name)")
                    invalid += 1
                    continue
                }
                guard let si = SpiderInfo.read(contentsOf: siURL, includePTokens: false), si.pages > 0 else {
                    logs.append("无效的 .ehviewer：\(name)")
                    invalid += 1
                    if let dirGid, isMappedDirectory(dir, for: dirGid) { resetGids.append(dirGid) }
                    continue
                }
                if activeGids.contains(si.gid) { continue }
                if si.token == DownloadManager.localToken || (infos[si.gid].map(DownloadManager.isLocalOnly) ?? false) {
                    continue
                }
                // 只统计规范命名的图片文件（%08d.ext），避免把 ComicInfo.xml 等附属文件计入页数导致误删
                let images = sub.filter { SpiderNaming.imageIndex(fromFilename: $0.lastPathComponent) != nil }
                // 只有每个待删文件都对应唯一有效页，才按缺页处理。
                if images.count < si.pages,
                   (try? DownloadManager.downloadedPages(in: dir, total: si.pages)) == images.count {
                    logs.append("文件数不一致：\(name)，应为 \(si.pages)，实际 \(images.count)")
                    invalid += 1
                    for f in images {
                        try? fm.removeItem(at: f)
                    }
                    if isMappedDirectory(dir, for: si.gid) { resetGids.append(si.gid) }
                }
            }
            return (invalid, logs, resetGids)
        }.value
        guard downloadRoot == root, !isMigratingDownloads else { return (result.0, result.1) }
        var changed = false
        for gid in result.2 {
            guard downloads.currentGid != gid, !downloads.waitList.contains(gid) else { continue }
            if var info = downloads.downloadInfo(gid), !DownloadManager.isLocalOnly(info) {
                info.state = DownloadInfo.stateNone
                try? database.putDownloadInfo(info)
                changed = true
            }
        }
        if changed { downloads.reloadFromDatabase() }
        return (result.0, result.1)
    }
}
