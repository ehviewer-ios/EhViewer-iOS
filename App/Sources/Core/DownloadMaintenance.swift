import Foundation
import EhCore
import EhStorage
import EhSpider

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

    /// 恢复下载项：扫描下载目录中不在列表里的画廊目录（.ehviewer、eh-metadata.json 或 ComicInfo.xml 中有 gid/token），
    /// 优先用本地伴生元数据离线恢复完整信息与标签，缺失时再通过 API 补全。列出未能恢复的项目及原因。
    func restoreDownloadItems() async throws -> [DownloadCheck] {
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
        struct Candidate: Sendable {
            let gid: Int64
            let token: String
            let dirname: String
            let sidecar: GallerySidecarMetadata?
            let comicInfo: ComicInfo?
            let pages: Int
            let finished: Int
            let missing: [Int]
        }
        let (found, problems) = await Task.detached {
            var result: [Candidate] = []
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
                result.append(Candidate(gid: gid, token: token, dirname: dir.lastPathComponent,
                                        sidecar: meta.sidecar, comicInfo: meta.comicInfo, pages: pages, finished: finished, missing: missing))
            }
            return (result, issues)
        }.value
        checks += problems
        let groups = Dictionary(grouping: found, by: \.gid)
        let candidates = found.filter { c in
            if groups[c.gid]?.count == 1 { return true }
            checks.append(.init(.conflict, name: c.dirname, detail: "多个目录指向同一画廊，未自动选择"))
            return false
        }
        guard !candidates.isEmpty else { return checks }

        // 仅对本地伴生元数据缺少标题或标签的条目联网补全
        let needApi = candidates.filter { ($0.sidecar?.title?.isEmpty ?? true) || ($0.sidecar?.tags.isEmpty ?? true) }
        let placeholders = needApi.map { GalleryInfo(gid: $0.gid, token: $0.token) }
        let filled = placeholders.isEmpty ? [] : await api.fillGalleryListByApiBestEffort(placeholders, referer: site.referer)
        let byGid = Dictionary(filled.map { ($0.gid, $0) }, uniquingKeysWith: { a, _ in a })
        var restoredGids: [Int64] = []
        for c in candidates {
            var info: GalleryInfo
            if let sidecar = c.sidecar, sidecar.gid == c.gid, sidecar.token == c.token {
                info = sidecar.toGalleryInfo()
                if let remote = byGid[c.gid] {
                    if info.thumb?.isEmpty ?? true { info.thumb = remote.thumb }
                    if info.title?.isEmpty ?? true { info.title = remote.title }
                    if info.titleJpn?.isEmpty ?? true { info.titleJpn = remote.titleJpn }
                    if info.category == .unknown { info.category = remote.category }
                }
            } else if let remote = byGid[c.gid] {
                info = remote
            } else {
                info = GalleryInfo(
                    gid: c.gid,
                    token: c.token,
                    title: c.comicInfo?.title,
                    titleJpn: c.comicInfo?.localizedSeries,
                    category: c.comicInfo?.inferredCategory ?? .unknown,
                    posted: c.comicInfo?.formattedDate,
                    uploader: c.comicInfo?.writer ?? c.comicInfo?.publisher,
                    rating: c.comicInfo?.communityRating ?? 0
                )
            }
            if info.title?.isEmpty ?? true { info.title = c.dirname.isEmpty ? String(c.gid) : c.dirname }
            let restoredLabel = c.sidecar?.downloadLabel
            guard !downloads.containDownloadInfo(c.gid), downloadRoot == root, !isMigratingDownloads else {
                checks.append(.init(.conflict, name: c.dirname, detail: "下载列表或存储位置已变化"))
                continue
            }
            let complete = c.pages > 0 && c.finished == c.pages
            var item = DownloadInfo(info, state: complete ? DownloadInfo.stateFinish : DownloadInfo.stateNone,
                                    time: EhDatabase.currentTimeMillis(), label: restoredLabel)
            item.total = max(0, c.pages)
            item.downloaded = c.finished
            item.finished = c.finished
            item.legacy = max(0, item.total - c.finished)
            do { try downloads.registerDirectory(item, dirname: c.dirname) }
            catch {
                checks.append(.init(.failed, name: c.dirname, detail: "保存下载记录失败"))
                continue
            }
            let localTags = c.sidecar?.namespacedTags ?? c.comicInfo?.extractNamespacedTags() ?? byGid[c.gid]?.simpleTags ?? []
            if !localTags.isEmpty {
                do { try database.saveGalleryTags(GalleryTags(gid: c.gid, namespacedTags: localTags)) }
                catch {
                    checks.append(.init(.failed, name: c.dirname, detail: "已恢复图片，保存标签失败"))
                    continue
                }
            }
            restoredGids.append(c.gid)
            checks.append(.init(item, success: .added, missingPages: c.missing))
        }
        downloadTags.refresh(self)
        if !restoredGids.isEmpty {
            syncDownloadThumbnails(for: restoredGids)
        }
        return checks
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

    func cleanRedundantDownloads(_ approved: [RedundantDownload]) async throws -> Int {
        guard startupError == nil, !isMigratingDownloads, !downloads.isImporting, let root = downloadRoot else {
            throw SpiderImportError.downloadLocationUnavailable
        }
        beginStorageOperation()
        defer { endStorageOperation() }
        let db = database
        let known = Set(downloads.order)
        return try await Task.detached {
            try RedundantDownload.remove(approved, in: root, database: db, excluding: known)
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
                    if let dirGid, isMappedDirectory(dir, for: dirGid) { resetGids.append(dirGid) }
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
