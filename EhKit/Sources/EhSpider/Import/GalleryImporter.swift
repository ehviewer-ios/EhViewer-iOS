import EhCore
import EhStorage
import Foundation
import ZIPFoundation

/// 本地导入：压缩包、图片文件夹、Android 下载目录、归档下载完成后的 zip、以及带伴生元数据的 CBZ。
/// 对应 Android `DownloadArchiveImporter`、`DownloadAlbumImporter`、`ArchiverDownloadCompleter.importGallery`。
/// 文件操作在后台执行，登记下载项在主线程。
extension DownloadManager {
    /// 导入相册的 archiveUri 前缀（`DownloadAlbumImporter.URI_PREFIX`）
    public nonisolated static let localAlbumURIPrefix = "local-album:"
    public nonisolated static let localToken = "local"
    public nonisolated static let localThumb = "local"
    public nonisolated static let localAlbumUploader = "Local Album"
    public nonisolated static let localArchiveUploader = "Local Archive"
    public nonisolated static let thumbFilename = ".thumb"

    /// 对应 `DownloadAlbumImporter.isLocalAlbum`
    public nonisolated static func isLocalAlbum(_ info: DownloadInfo) -> Bool {
        info.archiveUri?.hasPrefix(localAlbumURIPrefix) ?? false
    }

    /// 是否为导入的压缩包（阅读时应使用 `ArchiveSource`）
    public nonisolated static func isLocalArchive(_ info: DownloadInfo) -> Bool {
        guard let uri = info.archiveUri else { return false }
        return !uri.hasPrefix(localAlbumURIPrefix)
    }

    /// 解析本地压缩包的实际文件位置：优先 `archiveUri` 原路径，失效时按文件名在当前归档目录中回退查找
    public nonisolated static func resolvedArchiveURL(
        for info: DownloadInfo,
        archiveDirectory: URL?,
        fileManager: FileManager = .default
    ) -> URL? {
        guard isLocalArchive(info), let s = info.archiveUri, let u = URL(string: s), u.isFileURL else {
            return nil
        }
        if fileManager.fileExists(atPath: u.path) { return u }
        if let dir = archiveDirectory {
            let fallback = dir.appendingPathComponent(u.lastPathComponent)
            if fileManager.fileExists(atPath: fallback.path) { return fallback }
        }
        return u
    }

    /// 生成不冲突的本地 gid（毫秒时间戳，与 Android 一致）
    private func uniqueLocalGid() -> Int64 {
        var gid = now()
        while infos[gid] != nil || ((try? database.containDownloadInfo(gid: gid)) ?? false) { gid += 1 }
        return gid
    }

    // MARK: - 压缩包（对应 DownloadArchiveImporter，扩展支持 CBZ 元数据还原）

    /// 从压缩包中提取的内嵌元数据快照
    private struct ArchiveMetadataSnapshot: Sendable {
        let imageCount: Int
        let sidecar: GallerySidecarMetadata?
        let comicInfo: ComicInfo?
        let spiderInfo: SpiderInfo?
    }

    /// 读取压缩包内的 `eh-metadata.json`、`ComicInfo.xml`、`.ehviewer` 与图片数
    private nonisolated static func inspectArchiveMetadata(_ url: URL) throws -> ArchiveMetadataSnapshot {
        let archive = try ArchiveSource.openArchive(url)
        let imageEntries = ArchiveSource.imageEntryPaths(of: archive)
        if imageEntries.isEmpty { throw SpiderImportError.noImages }

        var sidecar: GallerySidecarMetadata?
        var comicInfo: ComicInfo?
        var spiderInfo: SpiderInfo?

        for entry in archive where entry.type == .file {
            let path = entry.path
            if path.hasPrefix("__MACOSX/") { continue }
            let base = ArchiveExtractor.entryBaseName(path)
            if base.hasPrefix("._") { continue }

            if base.caseInsensitiveCompare(GallerySidecarMetadata.filename) == .orderedSame, sidecar == nil {
                if let data = readSmallEntry(entry, from: archive, limit: 1024 * 1024) {
                    sidecar = try? GallerySidecarMetadata.decodeJSON(data)
                }
            } else if base.caseInsensitiveCompare(ComicInfo.filename) == .orderedSame, comicInfo == nil {
                if let data = readSmallEntry(entry, from: archive, limit: 512 * 1024) {
                    comicInfo = ComicInfo.parse(data: data)
                }
            } else if base == SpiderNaming.spiderInfoFilename, spiderInfo == nil {
                if let data = readSmallEntry(entry, from: archive, limit: 512 * 1024) {
                    spiderInfo = SpiderInfo.read(data, includePTokens: true)
                }
            }
        }
        return ArchiveMetadataSnapshot(imageCount: imageEntries.count, sidecar: sidecar,
                                       comicInfo: comicInfo, spiderInfo: spiderInfo)
    }

    private nonisolated static func readSmallEntry(_ entry: Entry, from archive: Archive, limit: Int) -> Data? {
        guard entry.uncompressedSize <= UInt64(limit) else { return nil }
        var data = Data()
        data.reserveCapacity(Int(entry.uncompressedSize))
        do {
            _ = try archive.extract(entry) { chunk in
                if data.count + chunk.count <= limit { data.append(chunk) }
            }
            return data
        } catch {
            return nil
        }
    }

    /// 导入 zip / cbz：
    /// - 若包内含有效 E-Hentai 元数据（`eh-metadata.json` / `ComicInfo.xml` `<Web>` / `.ehviewer`）：
    ///   直接解压还原为原生下载项，离线恢复完整元数据、下载标签与 `Gallery_Tags`；
    /// - 否则作为本地压缩包登记（并尽可能解析其中的 `ComicInfo.xml` / `eh-metadata.json` 写入标题、作者与标签）。
    /// - Parameter copyInto: 本地压缩包复制目标目录（避免依赖外部文件权限）
    /// - Parameter restoreOriginalLabel: `label == nil` 时是否还原包内 `downloadLabel`
    @discardableResult
    public func importArchive(
        _ url: URL,
        copyInto: URL? = nil,
        label: String? = nil,
        restoreOriginalLabel: Bool = true
    ) async throws -> DownloadInfo {
        activeImports += 1
        defer { activeImports -= 1 }
        try SpiderImportError.checkArchiveFormat(url)
        let uriString = url.absoluteString
        if infos.values.contains(where: { $0.archiveUri == uriString }) { throw SpiderImportError.alreadyImported }

        let snapshot = try await Task.detached { try Self.inspectArchiveMetadata(url) }.value

        // 分支 A：带有效 E-Hentai gid/token 的 CBZ，解压还原为原生下载项
        if let ehIdentity = Self.extractEhIdentity(from: snapshot) {
            return try await importEhArchive(
                url,
                gid: ehIdentity.gid,
                token: ehIdentity.token,
                snapshot: snapshot,
                label: label,
                restoreOriginalLabel: restoreOriginalLabel
            )
        }

        // 分支 B：普通本地压缩包（仍解析内嵌 ComicInfo.xml / eh-metadata.json 补齐标题、作者与标签）
        let existingArchiveURLs: [URL] = infos.values.compactMap { info in
            guard Self.isLocalArchive(info), let s = info.archiveUri, let u = URL(string: s), u.isFileURL else { return nil }
            return u
        }

        let finalURL: URL = try await Task.detached {
            guard let dir = copyInto else { return url }
            let fm = FileManager.default
            let srcSize = ImageFiles.fileSize(url, fileManager: fm)
            let srcStem = url.deletingPathExtension().lastPathComponent
            let srcExt = url.pathExtension.lowercased()
            for existing in existingArchiveURLs where existing.pathExtension.lowercased() == srcExt {
                let existingStem = existing.deletingPathExtension().lastPathComponent
                let nameMatches = existingStem == srcStem || existingStem.hasPrefix(srcStem + " (")
                guard nameMatches, ImageFiles.fileSize(existing, fileManager: fm) == srcSize, srcSize > 0 else { continue }
                if Self.filesLikelyIdentical(url, existing) {
                    throw SpiderImportError.alreadyImported
                }
            }
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            var dst = dir.appendingPathComponent(url.lastPathComponent)
            if dst.standardizedFileURL == url.standardizedFileURL { return url }
            var n = 1
            while fm.fileExists(atPath: dst.path) {
                dst = dir.appendingPathComponent("\(srcStem) (\(n)).\(url.pathExtension)")
                n += 1
            }
            do { try fm.copyItem(at: url, to: dst) } catch { throw SpiderImportError.copyFailed(SpiderMessages.readable(error)) }
            return dst
        }.value

        let gid = uniqueLocalGid()
        let sidecar = snapshot.sidecar
        let comic = snapshot.comicInfo
        let resolvedTitle = sidecar?.title ?? comic?.title ?? url.deletingPathExtension().lastPathComponent
        let resolvedTitleJpn = sidecar?.titleJpn ?? comic?.localizedSeries
        let resolvedCategory = sidecar?.category ?? comic?.inferredCategory.rawValue ?? EhCategory.unknown.rawValue
        let resolvedUploader = sidecar?.uploader ?? comic?.writer ?? comic?.publisher ?? Self.localArchiveUploader
        let resolvedPosted = sidecar?.posted ?? comic?.formattedDate
        let resolvedRating = sidecar?.rating ?? comic?.communityRating ?? -1
        let resolvedLabel = Self.resolveImportLabel(explicit: label, metadataLabel: sidecar?.downloadLabel,
                                                    restoreOriginal: restoreOriginalLabel)

        var info = DownloadInfo(
            gid: gid,
            token: "",
            title: resolvedTitle,
            titleJpn: resolvedTitleJpn,
            category: resolvedCategory,
            posted: resolvedPosted,
            uploader: resolvedUploader,
            rating: resolvedRating,
            simpleLanguage: sidecar?.simpleLanguage,
            state: DownloadInfo.stateFinish,
            legacy: 0,
            time: now(),
            label: resolvedLabel,
            archiveUri: finalURL.absoluteString
        )
        info.total = snapshot.imageCount
        info.finished = snapshot.imageCount
        info.downloaded = snapshot.imageCount
        if let resolvedLabel { addLabel(resolvedLabel) }
        addDownload([info])
        saveImportedTags(gid: gid, sidecar: sidecar, comicInfo: comic)
        return infos[gid] ?? info
    }

    private nonisolated static func extractEhIdentity(from snapshot: ArchiveMetadataSnapshot) -> (gid: Int64, token: String)? {
        if let sidecar = snapshot.sidecar, sidecar.hasValidEhIdentity {
            return (sidecar.gid, sidecar.token)
        }
        if let web = snapshot.comicInfo?.ehIdentity, web.gid > 0, !web.token.isEmpty {
            return (web.gid, web.token)
        }
        if let si = snapshot.spiderInfo, si.gid > 0, let token = si.token, !token.isEmpty, token != localToken {
            return (si.gid, token)
        }
        return nil
    }

    /// .db 只携带记录。相同身份的画廊仍可补齐缺失目录，已有文件和活动任务不动。
    private func checkImportIdentity(gid: Int64, token: String) throws {
        guard let old = infos[gid] else { return }
        guard old.archiveUri == nil, !token.isEmpty, old.token == token else {
            throw SpiderImportError.copyFailed("画廊 \(gid) 与已有记录不符，已保留原记录")
        }
        guard currentGid != gid, !waitList.contains(gid), downloadDirectory(for: gid) == nil else {
            throw SpiderImportError.alreadyImported
        }
    }

    private func importEhArchive(
        _ url: URL,
        gid: Int64,
        token: String,
        snapshot: ArchiveMetadataSnapshot,
        label: String?,
        restoreOriginalLabel: Bool
    ) async throws -> DownloadInfo {
        try checkImportIdentity(gid: gid, token: token)
        guard let root = location.root else { throw SpiderImportError.downloadLocationUnavailable }

        let sidecar = snapshot.sidecar
        let comic = snapshot.comicInfo
        let fallbackTitle = url.deletingPathExtension().lastPathComponent
        let title = sidecar?.title ?? comic?.title ?? fallbackTitle
        let titleJpn = sidecar?.titleJpn ?? comic?.localizedSeries
        let category = sidecar?.category ?? comic?.inferredCategory.rawValue ?? EhCategory.unknown.rawValue
        let posted = sidecar?.posted ?? comic?.formattedDate
        let uploader = sidecar?.uploader ?? comic?.writer ?? comic?.publisher
        let rating = sidecar?.rating ?? comic?.communityRating ?? 0
        let resolvedLabel = Self.resolveImportLabel(explicit: label, metadataLabel: sidecar?.downloadLabel,
                                                    restoreOriginal: restoreOriginalLabel)
        let timestamp = (sidecar?.downloadTime ?? 0) > 0 ? sidecar!.downloadTime : now()

        var gi = GalleryInfo(
            gid: gid,
            token: token,
            title: title,
            titleJpn: titleJpn,
            category: EhCategory(rawValue: category),
            posted: posted,
            uploader: uploader,
            rating: rating,
            simpleTags: Self.mergedNamespacedTags(sidecar: sidecar, comicInfo: comic),
            pages: snapshot.imageCount,
            simpleLanguage: sidecar?.simpleLanguage
        )
        if gi.simpleLanguage == nil { gi.generateSimpleLanguage() }

        // 暂存阶段不更改数据库映射。解压成功后再一起登记目录与下载状态。
        let dirname = SpiderNaming.downloadDirname(for: gi, preferJapanese: location.preferJapaneseTitle)
        let dir = root.appendingPathComponent(dirname, isDirectory: true)

        let spiderInfoCache = spiderInfoCache
        let existingSpiderInfo = snapshot.spiderInfo
        let extractedCount = try await Task.detached {
            let fm = FileManager.default
            let archive = try ArchiveSource.openArchive(url)
            let entries = ArchiveSource.imageEntryPaths(of: archive)
            if entries.isEmpty { throw SpiderImportError.noImages }

            let staging = dir.deletingLastPathComponent()
                .appendingPathComponent(".import-\(gid)-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: staging) }

            for (idx, entry) in entries.enumerated() {
                let ext = ImageFiles.imageExtension(ofFilename: entry.path)
                let outFile = staging.appendingPathComponent(SpiderNaming.imageFilename(index: idx, extension: ext))
                _ = try archive.extract(entry, to: outFile)
            }

            // 写入 .ehviewer（保留原有 pToken / startPage）
            var si = (existingSpiderInfo?.gid == gid)
                ? existingSpiderInfo!
                : SpiderInfo(startPage: 0, gid: gid, token: token, pages: entries.count)
            si.pages = entries.count
            if si.token?.isEmpty ?? true { si.token = token }
            try? si.write(to: staging.appendingPathComponent(SpiderNaming.spiderInfoFilename))

            // 保留包内伴生元数据（若有）
            for entry in archive where entry.type == .file {
                let base = ArchiveExtractor.entryBaseName(entry.path)
                if base.caseInsensitiveCompare(GallerySidecarMetadata.filename) == .orderedSame {
                    _ = try? archive.extract(entry, to: staging.appendingPathComponent(GallerySidecarMetadata.filename))
                } else if base.caseInsensitiveCompare(ComicInfo.filename) == .orderedSame {
                    _ = try? archive.extract(entry, to: staging.appendingPathComponent(ComicInfo.filename))
                }
            }

            if fm.fileExists(atPath: dir.path) {
                throw SpiderImportError.copyFailed("目标目录已存在：\(dir.lastPathComponent)")
            }
            try fm.moveItem(at: staging, to: dir)
            spiderInfoCache?.write(si)
            return entries.count
        }.value

        var info = DownloadInfo(
            gi,
            state: DownloadInfo.stateFinish,
            time: timestamp,
            label: resolvedLabel
        )
        info.legacy = 0
        info.total = extractedCount
        info.finished = extractedCount
        info.downloaded = extractedCount

        info = try registerDirectory(info, dirname: dirname)
        let savedTags = saveImportedTags(gid: gid, sidecar: sidecar, comicInfo: comic)
        // 若包内缺少某份伴生文件，顺手补齐
        if !GalleryMetadataWriter.hasSidecarMetadata(in: dir) {
            _ = try? GalleryMetadataWriter.write(info: info, tags: savedTags, pages: extractedCount, to: dir)
        }
        return infos[gid] ?? info
    }

    /// 递归收集文件夹中的 zip / cbz 压缩包（按路径自然排序，忽略 `__MACOSX` 与隐藏文件）
    public nonisolated static func collectArchiveFiles(in root: URL, fileManager: FileManager = .default) -> [URL] {
        guard ImageFiles.isDirectory(root, fileManager: fileManager) else { return [] }
        var out: [URL] = []
        func walk(_ dir: URL) {
            guard let children = try? fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
            for child in children {
                let name = child.lastPathComponent
                if name.hasPrefix(".") || name == "__MACOSX" { continue }
                if ImageFiles.isDirectory(child, fileManager: fileManager) {
                    walk(child)
                } else if SpiderImportError.supportedArchiveExtensions.contains(child.pathExtension.lowercased()) {
                    out.append(child)
                }
            }
        }
        walk(root)
        let prefix = root.standardizedFileURL.path
        return out.sorted { a, b in
            let pa = String(a.standardizedFileURL.path.dropFirst(prefix.count))
            let pb = String(b.standardizedFileURL.path.dropFirst(prefix.count))
            return NaturalComparator.compare(pa, pb) < 0
        }
    }

    /// 判断目录是否为“压缩包集合目录”（无 Eh 画廊目录信息且无散图，但内含 zip / cbz）
    public nonisolated static func isArchiveBundleFolder(_ url: URL, fileManager: FileManager = .default) -> Bool {
        if detectEhDirectory(in: url) != nil { return false }
        if !ArchiveExtractor.collectImageFiles(url, fileManager: fileManager).isEmpty { return false }
        return !collectArchiveFiles(in: url, fileManager: fileManager).isEmpty
    }

    /// 批量导入文件夹（含子目录）中的所有 zip / cbz 压缩包
    public func importArchivesInFolder(
        _ root: URL,
        copyInto: URL? = nil,
        label: String? = nil,
        restoreOriginalLabel: Bool = true
    ) async -> [Result<DownloadInfo, Error>] {
        activeImports += 1
        defer { activeImports -= 1 }
        let archives = await Task.detached { Self.collectArchiveFiles(in: root) }.value
        var results: [Result<DownloadInfo, Error>] = []
        for file in archives {
            do {
                let info = try await importArchive(file, copyInto: copyInto, label: label,
                                                   restoreOriginalLabel: restoreOriginalLabel)
                results.append(.success(info))
            } catch {
                results.append(.failure(error))
            }
        }
        return results
    }

    // MARK: - 文件夹

    /// 导入文件夹：
    /// - 含有效 `.ehviewer` 或伴生元数据（`eh-metadata.json` / `ComicInfo.xml` 含合法 gid/token）：
    ///   恢复 gid / token 与全部离线元数据，复制到下载根目录并登记；
    /// - 否则按相册导入（对应 DownloadAlbumImporter）：图片按自然排序复制为 %08d.ext，登记为本地画廊。
    @discardableResult
    public func importFolder(
        _ url: URL,
        label: String? = nil,
        move: Bool = false,
        restoreOriginalLabel: Bool = true
    ) async throws -> DownloadInfo {
        activeImports += 1
        defer { activeImports -= 1 }
        guard ImageFiles.isDirectory(url) else { throw SpiderImportError.notADirectory }
        let detected = await Task.detached { Self.detectEhDirectory(in: url) }.value
        if let (dir, info, sidecar, comic) = detected {
            return try await importAndroidDownloadDirectory(
                dir,
                spiderInfo: info,
                sidecar: sidecar,
                comicInfo: comic,
                label: label,
                move: move,
                restoreOriginalLabel: restoreOriginalLabel
            )
        }
        return try await importAlbum(url, label: label, restoreOriginalLabel: restoreOriginalLabel)
    }

    /// 导入整个下载根目录（如 Android 的 EhViewer/download）：每个含 `.ehviewer` / 伴生元数据的子目录一个画廊。已存在的跳过
    public func importDownloadRoot(
        _ root: URL,
        label: String? = nil,
        move: Bool = false,
        restoreOriginalLabel: Bool = true
    ) async -> [Result<DownloadInfo, Error>] {
        activeImports += 1
        defer { activeImports -= 1 }
        let children = ((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [])
            .filter { ImageFiles.isDirectory($0) }
            .sorted { NaturalComparator.compare($0.lastPathComponent, $1.lastPathComponent) < 0 }
        var results: [Result<DownloadInfo, Error>] = []
        for dir in children {
            guard let (_, info, sidecar, comic) = Self.detectEhDirectory(in: dir, recurseSingleChild: false) else { continue }
            do {
                results.append(.success(try await importAndroidDownloadDirectory(
                    dir,
                    spiderInfo: info,
                    sidecar: sidecar,
                    comicInfo: comic,
                    label: label,
                    move: move,
                    restoreOriginalLabel: restoreOriginalLabel
                )))
            } catch {
                results.append(.failure(error))
            }
        }
        return results
    }

    /// 在目录或其导入根中查找有效 `.ehviewer` 或伴生 Eh 元数据
    private nonisolated static func detectEhDirectory(
        in url: URL,
        recurseSingleChild: Bool = true
    ) -> (URL, SpiderInfo, GallerySidecarMetadata?, ComicInfo?)? {
        var candidates = [url]
        if recurseSingleChild, let root = ArchiveExtractor.resolveImportRoot(url), root != url {
            candidates.append(root)
        }
        for dir in candidates {
            let meta = GalleryMetadataWriter.read(in: dir)
            let siFile = dir.appendingPathComponent(SpiderNaming.spiderInfoFilename)
            if let si = SpiderInfo.read(contentsOf: siFile, includePTokens: true),
               si.gid >= 0, let token = si.token, !token.isEmpty, token != localToken {
                return (dir, si, meta.sidecar, meta.comicInfo)
            }
            if let sidecar = meta.sidecar, sidecar.hasValidEhIdentity {
                let si = SpiderInfo(gid: sidecar.gid, token: sidecar.token, pages: sidecar.pages)
                return (dir, si, sidecar, meta.comicInfo)
            }
            if let comic = meta.comicInfo, let id = comic.ehIdentity, id.gid > 0, !id.token.isEmpty {
                let si = SpiderInfo(gid: id.gid, token: id.token, pages: comic.pageCount ?? 0)
                return (dir, si, meta.sidecar, comic)
            }
        }
        return nil
    }

    /// 在目录或其导入根中查找有效 `.ehviewer`（保留供已有测试与外部调用）
    nonisolated static func findSpiderInfo(in url: URL) -> (URL, SpiderInfo)? {
        var candidates = [url]
        if let root = ArchiveExtractor.resolveImportRoot(url), root != url { candidates.append(root) }
        for dir in candidates {
            let file = dir.appendingPathComponent(SpiderNaming.spiderInfoFilename)
            if let info = SpiderInfo.read(contentsOf: file), info.gid >= 0, let token = info.token, !token.isEmpty {
                return (dir, info)
            }
        }
        return nil
    }

    /// 由目录名推断标题："gid-标题" → "标题"
    nonisolated static func title(fromDirname name: String, gid: Int64) -> String {
        let prefix = SpiderNaming.downloadDirnamePrefix(gid: gid)
        if name.hasPrefix(prefix), name.count > prefix.count { return String(name.dropFirst(prefix.count)) }
        return name
    }

    /// .db 和 Wi-Fi 的下载记录可能先于图片到达。仅在目录身份和页码都吻合时标记完成。
    @discardableResult
    public func reconcileDownloadFiles(_ gids: Set<Int64>) async -> Int {
        guard !gids.isEmpty, let root = location.root else { return 0 }
        let records = gids.compactMap { infos[$0] }.filter {
            $0.archiveUri == nil && ($0.state == DownloadInfo.stateNone || $0.state == DownloadInfo.stateFinish)
        }
        guard !records.isEmpty else { return 0 }
        activeImports += 1
        defer { activeImports -= 1 }
        let db = database
        let checked = await Task.detached {
            var result: [(DownloadInfo, Int, Int, String?)] = []
            // 备份可能没有目录映射，或只记录了旧目录名。一次枚举，避免逐条扫描整个根目录。
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
            guard let mappings = try? db.allDownloadDirnames(),
                  let entries = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys))
            else { return result }
            var stored: [Int64: String] = [:]
            for entry in mappings { stored[entry.gid] = entry.dirname }
            var directories: [String: URL] = [:]
            var byGid: [Int64: [String]] = [:]
            for url in entries {
                guard let values = try? url.resourceValues(forKeys: keys),
                      values.isDirectory == true, values.isSymbolicLink != true else { continue }
                let name = url.lastPathComponent
                directories[name] = url
                if let dash = name.firstIndex(of: "-"), let gid = Int64(name[..<dash]) {
                    byGid[gid, default: []].append(name)
                }
            }
            for row in records {
                let mapped = stored[row.gid].flatMap { directories[$0] }
                let names = byGid[row.gid] ?? []
                // 多个同编号目录时不猜测。只有身份一致才补写映射。
                let candidate = mapped ?? (names.count == 1 ? directories[names[0]] : nil)
                guard let dir = candidate, dir.lastPathComponent == SpiderNaming.sanitizeFilename(dir.lastPathComponent),
                      let (_, si, _, _) = Self.detectEhDirectory(in: dir, recurseSingleChild: false),
                      si.gid == row.gid, si.token == row.token, si.pages > 0,
                      let count = try? Self.downloadedPages(in: dir, total: si.pages) else {
                    if row.state == DownloadInfo.stateFinish { result.append((row, 0, 0, nil)) }
                    continue
                }
                result.append((row, si.pages, count, mapped == nil ? dir.lastPathComponent : nil))
            }
            return result
        }.value
        var restored = 0
        for (row, pages, finished, dirname) in checked {
            guard location.root == root, infos[row.gid] == row else { continue }
            var info = row
            let complete = pages > 0 && pages == finished
            info.state = complete ? DownloadInfo.stateFinish : DownloadInfo.stateNone
            info.total = pages
            info.finished = finished
            info.downloaded = finished
            info.legacy = pages - finished
            guard (try? applyDirectoryCheck(info, dirname: dirname)) != nil else { continue }
            if complete, row.state != DownloadInfo.stateFinish { restored += 1 }
        }
        return restored
    }

    /// 导入和恢复使用相同的页码校验。排除空文件、符号链接、重复扩展名和越界页。
    public nonisolated static func downloadedPages(in dir: URL, total: Int) throws -> Int {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys))
        var indices = Set<Int>()
        for file in files {
            guard let index = SpiderNaming.imageIndex(fromFilename: file.lastPathComponent),
                  total <= 0 || index < total else { continue }
            let values = try file.resourceValues(forKeys: keys)
            if values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? 0) > 0 {
                indices.insert(index)
            }
        }
        return indices.count
    }

    private func importAndroidDownloadDirectory(
        _ source: URL,
        spiderInfo: SpiderInfo,
        sidecar: GallerySidecarMetadata?,
        comicInfo: ComicInfo?,
        label: String?,
        move: Bool,
        restoreOriginalLabel: Bool
    ) async throws -> DownloadInfo {
        let gid = spiderInfo.gid
        guard let root = location.root else { throw SpiderImportError.downloadLocationUnavailable }
        let token = spiderInfo.token ?? sidecar?.token ?? ""
        try checkImportIdentity(gid: gid, token: token)
        let sourceName = source.lastPathComponent
        let title = sidecar?.title ?? comicInfo?.title ?? Self.title(fromDirname: sourceName, gid: gid)
        let dirname = sourceName.hasPrefix(SpiderNaming.downloadDirnamePrefix(gid: gid))
            ? SpiderNaming.sanitizeFilename(sourceName) : SpiderNaming.downloadDirname(gid: gid, title: title)
        let fallbackTime = now()

        let (dst, imageCount, timestamp): (URL, Int, Int64) = try await Task.detached {
            let fm = FileManager.default
            try? fm.createDirectory(at: root, withIntermediateDirectories: true)
            let dst = root.appendingPathComponent(dirname, isDirectory: true)
            if dst.standardizedFileURL.path != source.standardizedFileURL.path {
                if fm.fileExists(atPath: dst.path) {
                    throw SpiderImportError.copyFailed("目标目录已存在：\(dirname)")
                }
                do {
                    if move { try fm.moveItem(at: source, to: dst) } else { try fm.copyItem(at: source, to: dst) }
                } catch {
                    throw SpiderImportError.copyFailed(SpiderMessages.readable(error))
                }
            }
            let matchedCount = try Self.downloadedPages(in: dst, total: spiderInfo.pages)
            let ts = (sidecar?.downloadTime ?? 0) > 0
                ? sidecar!.downloadTime
                : SpiderNaming.galleryDirectoryTimestamp(dst, fallbackTime: fallbackTime, fileManager: fm)
            return (dst, matchedCount, ts)
        }.value

        // 总页数未知时，现有文件数不能证明已经下完。
        let totalPages = max(0, spiderInfo.pages)
        if totalPages > 0 {
            spiderInfoCache?.write(spiderInfo)
            let siURL = dst.appendingPathComponent(SpiderNaming.spiderInfoFilename)
            if !FileManager.default.fileExists(atPath: siURL.path) {
                try? spiderInfo.write(to: siURL)
            }
        }
        let complete = totalPages > 0 && imageCount == totalPages
        let resolvedLabel = Self.resolveImportLabel(explicit: label, metadataLabel: sidecar?.downloadLabel,
                                                    restoreOriginal: restoreOriginalLabel)
        var info = DownloadInfo(
            gid: gid,
            token: token,
            title: title,
            titleJpn: sidecar?.titleJpn ?? comicInfo?.localizedSeries,
            category: sidecar?.category ?? comicInfo?.inferredCategory.rawValue ?? EhCategory.unknown.rawValue,
            posted: sidecar?.posted ?? comicInfo?.formattedDate,
            uploader: sidecar?.uploader ?? comicInfo?.writer ?? comicInfo?.publisher,
            rating: sidecar?.rating ?? comicInfo?.communityRating ?? 0,
            simpleLanguage: sidecar?.simpleLanguage,
            state: complete ? DownloadInfo.stateFinish : DownloadInfo.stateNone,
            legacy: max(totalPages - imageCount, 0),
            time: timestamp,
            label: resolvedLabel
        )
        info.total = totalPages
        info.finished = imageCount
        info.downloaded = imageCount
        try registerDirectory(info, dirname: dirname)
        saveImportedTags(gid: gid, sidecar: sidecar, comicInfo: comicInfo)
        return infos[gid] ?? info
    }

    // MARK: - 相册（对应 DownloadAlbumImporter.processAlbumFolder）

    private func importAlbum(_ source: URL, label: String?, restoreOriginalLabel: Bool) async throws -> DownloadInfo {
        let archiveUri = Self.localAlbumURIPrefix + source.absoluteString
        if infos.values.contains(where: { $0.archiveUri == archiveUri }) { throw SpiderImportError.alreadyImported }
        guard location.root != nil else { throw SpiderImportError.downloadLocationUnavailable }

        let (images, meta): ([URL], (GallerySidecarMetadata?, ComicInfo?)) = await Task.detached {
            guard let root = ArchiveExtractor.resolveImportRoot(source) else { return ([], (nil, nil)) }
            let meta = GalleryMetadataWriter.read(in: root)
            let prefix = root.standardizedFileURL.path
            let list = ArchiveExtractor.collectImageFiles(root).sorted { a, b in
                let pa = a.standardizedFileURL.path.dropFirst(prefix.count)
                let pb = b.standardizedFileURL.path.dropFirst(prefix.count)
                return NaturalComparator.compare(String(pa), String(pb)) < 0
            }
            return (list, meta)
        }.value
        if images.isEmpty { throw SpiderImportError.noImages }

        let gid = uniqueLocalGid()
        var folderName = meta.0?.title ?? meta.1?.title ?? source.lastPathComponent
        if folderName.trimmingCharacters(in: .whitespaces).isEmpty { folderName = "imported_album_\(gid)" }
        let resolvedLabel = Self.resolveImportLabel(explicit: label, metadataLabel: meta.0?.downloadLabel,
                                                    restoreOriginal: restoreOriginalLabel)
        var info = DownloadInfo(
            gid: gid,
            token: Self.localToken,
            title: folderName,
            titleJpn: meta.0?.titleJpn ?? meta.1?.localizedSeries,
            thumb: Self.localThumb,
            category: meta.0?.category ?? meta.1?.inferredCategory.rawValue ?? EhCategory.unknown.rawValue,
            posted: meta.0?.posted ?? meta.1?.formattedDate,
            uploader: meta.0?.uploader ?? meta.1?.writer ?? Self.localAlbumUploader,
            rating: meta.0?.rating ?? meta.1?.communityRating ?? -1,
            simpleLanguage: meta.0?.simpleLanguage,
            state: DownloadInfo.stateFinish,
            legacy: 0,
            time: gid,
            label: resolvedLabel,
            archiveUri: archiveUri
        )
        guard let dir = location.galleryDownloadDir(for: info.galleryInfo) else {
            throw SpiderImportError.downloadLocationUnavailable
        }
        let spiderInfoCache = spiderInfoCache
        let copied: Int
        do {
            copied = try await Task.detached {
                let fm = FileManager.default
                do { try fm.createDirectory(at: dir, withIntermediateDirectories: true) } catch {
                    throw SpiderImportError.downloadLocationUnavailable
                }
                let n = ArchiveExtractor.copyImages(images, to: dir)
                if n == 0 { throw SpiderImportError.copyFailed("没有图片被复制") }
                let si = SpiderInfo(startPage: 0, gid: gid, token: Self.localToken, pages: n, previewPages: 0, previewPerPage: 0)
                try? si.write(to: dir.appendingPathComponent(SpiderNaming.spiderInfoFilename))
                spiderInfoCache?.write(si)
                let thumb = dir.appendingPathComponent(Self.thumbFilename)
                try? fm.removeItem(at: thumb)
                try? fm.copyItem(at: images[0], to: thumb)
                return n
            }.value
        } catch {
            try? FileManager.default.removeItem(at: dir)
            try? database.removeDownloadDirname(gid: gid)
            throw error
        }
        info.total = copied
        info.finished = copied
        info.downloaded = copied
        if let resolvedLabel { addLabel(resolvedLabel) }
        addDownload([info])
        let savedTags = saveImportedTags(gid: gid, sidecar: meta.0, comicInfo: meta.1)
        _ = try? GalleryMetadataWriter.write(info: info, tags: savedTags, pages: copied, to: dir)
        return infos[gid] ?? info
    }

    // MARK: - 归档下载完成（对应 ArchiverDownloadCompleter.importDownloadedZip）

    /// 解压归档 zip 到下载目录，写 `.ehviewer` 与伴生元数据，登记为已完成下载（标签 `label`，默认"档案"）。
    @discardableResult
    public func importDownloadedArchive(zip: URL, galleryInfo: GalleryInfo, tempDirectory: URL,
                                        label: String = DownloadManager.defaultArchiverLabel,
                                        deleteZip: Bool = true) async throws -> DownloadInfo {
        activeImports += 1
        defer { activeImports -= 1 }
        guard ImageFiles.isFile(zip) else { throw SpiderImportError.invalidArchive("文件不存在") }
        guard let dir = location.galleryDownloadDir(for: galleryInfo) else {
            throw SpiderImportError.downloadLocationUnavailable
        }
        let gid = galleryInfo.gid
        let token = galleryInfo.token
        if currentGid == gid { stopCurrentDownload() }
        let spiderInfoCache = spiderInfoCache
        let temp = tempDirectory.appendingPathComponent("archiver_\(gid)", isDirectory: true)
        let pages: Int = try await Task.detached {
            let fm = FileManager.default
            defer { try? fm.removeItem(at: temp) }
            try ArchiveExtractor.unzipArchive(zip, to: temp, fileManager: fm)
            guard let importRoot = ArchiveExtractor.resolveImportRoot(temp, fileManager: fm) else {
                throw SpiderImportError.noImages
            }
            let pictures = ArchiveExtractor.collectImageFiles(importRoot, fileManager: fm)
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            if pictures.isEmpty { throw SpiderImportError.noImages }
            do { try fm.createDirectory(at: dir, withIntermediateDirectories: true) } catch {
                throw SpiderImportError.downloadLocationUnavailable
            }
            let n = ArchiveExtractor.copyImages(pictures, to: dir, move: true, fileManager: fm)
            if n == 0 { throw SpiderImportError.copyFailed("没有图片被复制") }
            if let existing = try? fm.contentsOfDirectory(atPath: dir.path) {
                for name in existing {
                    if let idx = SpiderNaming.imageIndex(fromFilename: name), idx >= n {
                        try? fm.removeItem(at: dir.appendingPathComponent(name))
                    }
                }
            }
            let si = SpiderInfo(startPage: 0, gid: gid, token: token, pages: n)
            try? si.write(to: dir.appendingPathComponent(SpiderNaming.spiderInfoFilename))
            spiderInfoCache?.write(si)
            if deleteZip { try? fm.removeItem(at: zip) }
            return n
        }.value

        addLabel(label)
        if infos[gid] != nil {
            markFinished(gid, pages: pages)
        } else {
            addDownload(galleryInfo, label: label, state: DownloadInfo.stateFinish)
            markFinished(gid, pages: pages)
        }
        let result = infos[gid]!
        let existingTags = try? database.galleryTags(gids: [gid]).first
        _ = try? GalleryMetadataWriter.write(info: result, tags: existingTags, pages: pages, to: dir)
        return result
    }

    // MARK: - 辅助

    private nonisolated static func resolveImportLabel(
        explicit: String?,
        metadataLabel: String?,
        restoreOriginal: Bool
    ) -> String? {
        if let explicit, !explicit.isEmpty { return explicit }
        if restoreOriginal, let meta = metadataLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !meta.isEmpty {
            return meta
        }
        return nil
    }

    private nonisolated static func mergedNamespacedTags(
        sidecar: GallerySidecarMetadata?,
        comicInfo: ComicInfo?
    ) -> [String] {
        if let sidecar, !sidecar.tags.isEmpty {
            return sidecar.namespacedTags
        }
        return comicInfo?.extractNamespacedTags() ?? []
    }

    @discardableResult
    private func saveImportedTags(gid: Int64, sidecar: GallerySidecarMetadata?, comicInfo: ComicInfo?) -> GalleryTags? {
        let tags = Self.mergedNamespacedTags(sidecar: sidecar, comicInfo: comicInfo)
        guard !tags.isEmpty else { return nil }
        let row = GalleryTags(gid: gid, namespacedTags: tags)
        try? database.saveGalleryTags(row)
        return row
    }

    /// 比较两份同大小压缩包的首尾各 4 KiB，判断是否为同一文件（避免全量读大文件）
    private nonisolated static func filesLikelyIdentical(_ a: URL, _ b: URL) -> Bool {
        guard let ha = try? FileHandle(forReadingFrom: a),
              let hb = try? FileHandle(forReadingFrom: b) else { return false }
        defer { try? ha.close(); try? hb.close() }
        let sample = 4096
        guard let headA = try? ha.read(upToCount: sample),
              let headB = try? hb.read(upToCount: sample),
              headA == headB else { return false }
        let sizeA = ImageFiles.fileSize(a)
        if sizeA <= Int64(sample) { return true }
        let tailOffset = UInt64(max(sizeA - Int64(sample), 0))
        do {
            try ha.seek(toOffset: tailOffset)
            try hb.seek(toOffset: tailOffset)
            return (try ha.read(upToCount: sample)) == (try hb.read(upToCount: sample))
        } catch {
            return false
        }
    }
}
