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
        let items = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        return items.filter {
            let values = try? $0.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return values?.isDirectory == true && values?.isSymbolicLink != true
        }
    }

    /// 恢复下载项：扫描下载目录中不在列表里的画廊目录（.ehviewer、eh-metadata.json 或 ComicInfo.xml 中有 gid/token），
    /// 优先用本地伴生元数据离线恢复完整信息与标签，缺失时再通过 API 补全。返回恢复数量；nil 表示下载目录不可用
    func restoreDownloadItems() async -> Int? {
        guard startupError == nil, !isMigratingDownloads, let root = downloadRoot else { return nil }
        let known = Set(downloads.order)
        // 旧版恢复过的完整目录可能仍显示未下载。只修正页码完整的已有记录。
        let pending = Set(downloads.allInfoList.filter { $0.state == DownloadInfo.stateNone }.map(\.gid))
        let repaired = await downloads.reconcileDownloadFiles(pending)
        struct Candidate: Sendable {
            let gid: Int64
            let token: String
            let dirname: String
            let sidecar: GallerySidecarMetadata?
            let comicInfo: ComicInfo?
            let pages: Int
            let finished: Int
        }
        let candidates: [Candidate] = await Task.detached {
            var result: [Candidate] = []
            for dir in Self.subdirectories(of: root) {
                var gid: Int64 = -1
                var token: String?
                var pages = 0
                let meta = GalleryMetadataWriter.read(in: dir)
                let siURL = dir.appendingPathComponent(SpiderNaming.spiderInfoFilename)
                if let data = try? Data(contentsOf: siURL), let si = SpiderInfo.readHeader(data),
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
                guard gid > 0, let token, !known.contains(gid),
                      let finished = try? DownloadManager.downloadedPages(in: dir, total: pages) else { continue }
                result.append(Candidate(gid: gid, token: token, dirname: dir.lastPathComponent,
                                        sidecar: meta.sidecar, comicInfo: meta.comicInfo, pages: pages, finished: finished))
            }
            return result
        }.value
        guard !candidates.isEmpty else { return repaired }

        // 仅对本地伴生元数据缺少标题或标签的条目联网补全
        let needApi = candidates.filter { ($0.sidecar?.title?.isEmpty ?? true) || ($0.sidecar?.tags.isEmpty ?? true) }
        let placeholders = needApi.map { GalleryInfo(gid: $0.gid, token: $0.token) }
        let filled = placeholders.isEmpty ? [] : await api.fillGalleryListByApiBestEffort(placeholders, referer: site.referer)
        let byGid = Dictionary(filled.map { ($0.gid, $0) }, uniquingKeysWith: { a, _ in a })
        var count = repaired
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
            guard !downloads.containDownloadInfo(c.gid), downloadRoot == root, !isMigratingDownloads else { continue }
            let complete = c.pages > 0 && c.finished == c.pages
            var item = DownloadInfo(info, state: complete ? DownloadInfo.stateFinish : DownloadInfo.stateNone,
                                    time: EhDatabase.currentTimeMillis(), label: restoredLabel)
            item.total = max(0, c.pages)
            item.downloaded = c.finished
            item.finished = c.finished
            item.legacy = max(0, item.total - c.finished)
            guard (try? downloads.registerDirectory(item, dirname: c.dirname)) != nil else { continue }
            let localTags = c.sidecar?.namespacedTags ?? c.comicInfo?.extractNamespacedTags() ?? byGid[c.gid]?.simpleTags ?? []
            if !localTags.isEmpty {
                try? database.saveGalleryTags(GalleryTags(gid: c.gid, namespacedTags: localTags))
            }
            restoredGids.append(c.gid)
            count += 1
        }
        downloadTags.refresh(self)
        if !restoredGids.isEmpty {
            syncDownloadThumbnails(for: restoredGids)
        }
        return count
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
        let db = database
        let known = Set(downloads.order)
        return try await Task.detached {
            try RedundantDownload.remove(approved, in: root, database: db, excluding: known)
        }.value
    }

    /// 清理无效下载：跳过正在下载或排队的画廊；删除空目录；.ehviewer 缺失/无效、或图片数与页数不符的目录记为无效，
    /// 页数不符时仅删除其中图片文件（保留 ComicInfo.xml 等附属文件）并把下载项重置为未下载。返回无效数量与日志
    func cleanInvalidDownloads() async -> (count: Int, logs: [String]) {
        guard startupError == nil, !isMigratingDownloads, let root = downloadRoot,
              (try? database.allDownloadInfo()) != nil else { return (0, []) }
        let activeGids = Set([downloads.currentGid].compactMap { $0 } + downloads.waitList)
        let activeDirnames: Set<String> = Set(activeGids.compactMap { downloads.location.findDownloadDirname(gid: $0) })
        let result: (Int, [String], [Int64]) = await Task.detached {
            let fm = FileManager.default
            var invalid = 0
            var logs: [String] = []
            var resetGids: [Int64] = []
            for dir in Self.subdirectories(of: root) {
                let name = dir.lastPathComponent
                let dirGid = Int64(name.split(separator: "-").first ?? "")
                if activeDirnames.contains(name) || (dirGid.map { activeGids.contains($0) } ?? false) {
                    continue
                }
                guard let sub = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
                if sub.isEmpty {
                    logs.append("空目录：\(name)")
                    invalid += 1
                    try? fm.removeItem(at: dir)
                    if let dirGid { resetGids.append(dirGid) }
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
                    if let dirGid { resetGids.append(dirGid) }
                    continue
                }
                if activeGids.contains(si.gid) { continue }
                // 只统计规范命名的图片文件（%08d.ext），避免把 ComicInfo.xml 等附属文件计入页数导致误删
                let images = sub.filter { SpiderNaming.imageIndex(fromFilename: $0.lastPathComponent) != nil }
                if images.count != si.pages {
                    logs.append("文件数不一致：\(name)，应为 \(si.pages)，实际 \(images.count)")
                    invalid += 1
                    for f in images {
                        try? fm.removeItem(at: f)
                    }
                    resetGids.append(si.gid)
                }
            }
            return (invalid, logs, resetGids)
        }.value
        for gid in result.2 {
            if var info = downloads.downloadInfo(gid) {
                downloads.stopDownload(gid)
                info.state = DownloadInfo.stateNone
                try? database.putDownloadInfo(info)
            }
        }
        if !result.2.isEmpty { downloads.reloadFromDatabase() }
        return (result.0, result.1)
    }
}
