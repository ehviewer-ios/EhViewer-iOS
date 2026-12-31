import Foundation
import EhCore
import EhStorage
import ZIPFoundation

/// 对应 Android RestoreDownloadPreference。一个条目只记录一种最终结果，不输出令牌和完整路径。
public struct DownloadCheck: Identifiable, Sendable {
    public enum Outcome: String, CaseIterable, Sendable {
        case missing = "缺文件"
        case conflict = "冲突"
        case failed = "失败"
        case added = "新增"
        case repaired = "已补齐"
        case existing = "已存在"
    }

    public let id = UUID()
    public let gid: Int64?
    public let name: String
    public let outcome: Outcome
    public let detail: String

    public init(_ outcome: Outcome, name: String, gid: Int64? = nil, detail: String = "") {
        self.outcome = outcome
        self.name = name
        self.gid = gid
        self.detail = detail
    }

    public init(_ info: DownloadInfo, success: Outcome, missingPages: [Int] = []) {
        let name = info.title ?? info.titleJpn ?? String(info.gid)
        if info.state == DownloadInfo.stateFinish {
            self.init(success, name: name, gid: info.gid)
        } else {
            var progress = info.total > 0 ? "已有 \(info.finished) / \(info.total) 页" : "已有 \(info.finished) 页，总页数未知"
            if !missingPages.isEmpty {
                let pages = missingPages.map(String.init).joined(separator: "、")
                let suffix = info.total - info.finished > missingPages.count ? " 等" : ""
                progress += "，缺第 \(pages) 页\(suffix)"
            }
            self.init(.missing, name: name, gid: info.gid, detail: progress)
        }
    }
}

public struct DownloadConflict: LocalizedError, Sendable {
    public let reason: String
    public var errorDescription: String? { reason }
    init(_ reason: String) { self.reason = reason }
}

/// 同一批检查、导出或大小统计共用。仅在需要按文件名回退时建立同名索引。
public struct DownloadArchiveIndex: Sendable {
    private let infos: [Int64: DownloadInfo]
    private let directory: URL?

    public init(infos: [Int64: DownloadInfo], directory: URL?) {
        self.infos = infos
        self.directory = directory
    }

    private lazy var duplicates: Set<String> = {
        var names = Set<String>()
        var conflicts = Set<String>()
        for row in infos.values {
            guard let url = DownloadManager.resolvedArchiveURL(for: row, archiveDirectory: nil) else { continue }
            let name = url.lastPathComponent.lowercased()
            if !names.insert(name).inserted { conflicts.insert(name) }
        }
        return conflicts
    }()

    /// 原路径优先。合并数据库后，同名文件可能属于其他记录，需用户重新关联。
    public mutating func url(for info: DownloadInfo) throws -> URL? {
        guard let url = DownloadManager.resolvedArchiveURL(for: info, archiveDirectory: directory) else { return nil }
        if url.absoluteString != info.archiveUri, duplicates.contains(url.lastPathComponent.lowercased()) {
            throw DownloadConflict("多个下载项使用同名压缩包，请手动重新关联")
        }
        return url
    }
}

/// 对应 SpiderDen.findDownloadDirname。一次读取全部映射和一级目录，批量操作不逐本扫盘。
public struct DownloadDirectoryIndex: Sendable {
    public let directories: [String: URL]
    private var mapped: [Int64: String] = [:]
    private var byGid: [Int64: [String]] = [:]
    private var owners: [String: Set<Int64>] = [:]

    public init(root: URL, database: EhDatabase) throws {
        for entry in try database.allDownloadDirnames() {
            guard let name = entry.dirname else { continue }
            mapped[entry.gid] = name
            owners[name, default: []].insert(entry.gid)
        }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        let urls = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys),
                                                               options: [.skipsHiddenFiles])
        var dirs: [String: URL] = [:]
        for url in urls {
            try Task.checkCancellation()
            let values = try url.resourceValues(forKeys: keys)
            guard values.isDirectory == true, values.isSymbolicLink != true else { continue }
            let name = url.lastPathComponent
            dirs[name] = url
            if let dash = name.firstIndex(of: "-"), let gid = Int64(name[..<dash]) {
                byGid[gid, default: []].append(name)
            }
        }
        directories = dirs
    }

    public func validate(_ name: String, for gid: Int64) throws {
        guard directories[name] != nil, name == SpiderNaming.sanitizeFilename(name),
              owners[name]?.allSatisfy({ $0 == gid }) ?? true else {
            throw DownloadConflict("目录名无效，或已关联到其他记录")
        }
        if let dash = name.firstIndex(of: "-"), let prefix = Int64(name[..<dash]), prefix != gid {
            throw DownloadConflict("目录编号与画廊不符")
        }
    }

    public func directory(for gid: Int64) throws -> URL? {
        if let name = mapped[gid], let dir = directories[name] {
            try validate(name, for: gid)
            return dir
        }
        guard let names = byGid[gid], let name = names.first else { return nil }
        guard names.count == 1 else { throw DownloadConflict("存在 \(names.count) 个同编号目录，请手动选择") }
        try validate(name, for: gid)
        return directories[name]
    }

    func needsMapping(_ name: String, for gid: Int64) -> Bool { mapped[gid] != name }

    public func isExplicitlyMapped(_ name: String, for gid: Int64) -> Bool { mapped[gid] == name }

    public func mappedDirname(for gid: Int64) -> String? { mapped[gid] }
}

extension DownloadManager {
    /// 元数据来自用户提供的目录，拒绝跟随目录外的链接。
    public nonisolated static func recoveryMetadata(in dir: URL) throws
        -> (spider: SpiderInfo?, sidecar: GallerySidecarMetadata?, comicInfo: ComicInfo?) {
        let filenames = [SpiderNaming.spiderInfoFilename, GallerySidecarMetadata.filename, ComicInfo.filename]
        for name in filenames {
            let url = dir.appendingPathComponent(name)
            if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
                throw DownloadConflict("画廊元数据不能是符号链接")
            }
        }
        let spiderURL = dir.appendingPathComponent(SpiderNaming.spiderInfoFilename)
        let meta = GalleryMetadataWriter.read(in: dir)
        return (SpiderInfo.read(contentsOf: spiderURL, includePTokens: false), meta.sidecar, meta.comicInfo)
    }

    /// 原生画廊的伴生文件必须指向同一画廊。拒绝用元数据覆盖不匹配的记录。
    public nonisolated static func validateIdentity(gid: Int64, token: String, spider: SpiderInfo?,
                                                     sidecar: GallerySidecarMetadata?, comic: ComicInfo?) throws {
        var ids: [(Int64, String)] = []
        if let spider, let t = spider.token, !t.isEmpty { ids.append((spider.gid, t)) }
        if let sidecar, sidecar.hasValidEhIdentity { ids.append((sidecar.gid, sidecar.token)) }
        if let id = comic?.ehIdentity { ids.append((id.gid, id.token)) }
        guard gid > 0, !token.isEmpty, !ids.isEmpty, ids.allSatisfy({ $0 == (gid, token) }) else {
            throw DownloadConflict("画廊编号或令牌不符，已保留原记录")
        }
    }

    /// .db 和 Wi-Fi 的下载记录可能先于图片到达。只在身份、页码都匹配后标记完成。
    @discardableResult
    public func reconcileDownloadFiles(_ gids: Set<Int64>) async -> Int {
        await checkDownloadFiles(gids).filter { $0.outcome == .repaired }.count
    }

    public func checkDownloadFiles(_ gids: Set<Int64>, archiveDirectory: URL? = nil,
                                   index: DownloadDirectoryIndex? = nil) async -> [DownloadCheck] {
        let rows = gids.compactMap { infos[$0] }.filter {
            $0.state == DownloadInfo.stateNone || $0.state == DownloadInfo.stateFinish || $0.state == DownloadInfo.stateFailed
        }
        guard !rows.isEmpty else { return [] }
        guard let root = location.root else { return [.init(.failed, name: "下载目录不可用")] }
        activeImports += 1
        defer { activeImports -= 1 }
        let db = database
        let records = infos
        typealias Checked = (DownloadInfo, DownloadInfo?, String?, DownloadCheck)
        let checked: [Checked] = await Task.detached {
            let dirs: DownloadDirectoryIndex
            do { dirs = try index ?? DownloadDirectoryIndex(root: root, database: db) }
            catch { return [(rows[0], nil, nil, .init(.failed, name: "无法读取下载目录或数据库"))] }
            var archives = DownloadArchiveIndex(infos: records, directory: archiveDirectory)
            return rows.map { row -> Checked in
                let name = row.title ?? row.titleJpn ?? String(row.gid)
                func problem(_ outcome: DownloadCheck.Outcome, _ detail: String) -> Checked {
                    (row, nil, nil, .init(outcome, name: name, gid: row.gid, detail: detail))
                }
                do {
                    var info = row
                    if Self.isLocalArchive(row) {
                        guard let url = try archives.url(for: row), ImageFiles.isFile(url) else {
                            return problem(.missing, "找不到压缩包")
                        }
                        guard try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                            return problem(.conflict, "压缩包不能是符号链接")
                        }
                        guard let snapshot = try? Self.inspectArchiveMetadata(url) else {
                            return problem(.failed, "压缩包损坏或没有可读取的图片")
                        }
                        guard Self.extractEhIdentity(from: snapshot) == nil else {
                            return problem(.conflict, "压缩包属于其他画廊")
                        }
                        info.total = snapshot.imageCount
                        info.finished = snapshot.imageCount
                        info.downloaded = snapshot.imageCount
                        info.legacy = 0
                        info.state = DownloadInfo.stateFinish
                        return (row, info, nil, .init(info, success: row.state == info.state ? .existing : .repaired))
                    }
                    let incomplete = row.state == DownloadInfo.stateFailed ? DownloadInfo.stateFailed : DownloadInfo.stateNone
                    guard let dir = try dirs.directory(for: row.gid) else {
                        info.state = incomplete
                        info.finished = 0
                        info.downloaded = 0
                        info.legacy = max(0, info.total)
                        return (row, info, nil, .init(.missing, name: name, gid: row.gid, detail: "找不到画廊目录"))
                    }
                    let si = try Self.checkedDirectory(dir, gid: row.gid, token: row.token)
                    // 互传不发送原设备的路径，核对目录后在本机恢复相册标记。
                    if si.token == Self.localToken, info.archiveUri == nil {
                        info.archiveUri = Self.localAlbumURIPrefix + dir.absoluteString
                    }
                    let total = max(0, si.pages)
                    let (count, missing) = try Self.downloadPageSummary(in: dir, total: total)
                    let mapping = dirs.needsMapping(dir.lastPathComponent, for: row.gid) ? dir.lastPathComponent : nil
                    info.state = total > 0 && total == count ? DownloadInfo.stateFinish : incomplete
                    info.total = total
                    info.finished = count
                    info.downloaded = count
                    info.legacy = max(0, total - count)
                    let repaired = row.state != DownloadInfo.stateFinish || mapping != nil || row.archiveUri != info.archiveUri
                    return (row, info, mapping, .init(info, success: repaired ? .repaired : .existing, missingPages: missing))
                } catch let error as DownloadConflict {
                    return problem(.conflict, error.reason)
                } catch { return problem(.failed, "无法读取元数据或图片") }
            }
        }.value
        return checked.map { row, info, dirname, check in
            guard let info, row != info || dirname != nil else { return check }
            guard location.root == root, infos[row.gid] == row, !waitList.contains(row.gid), currentGid != row.gid else {
                return .init(.conflict, name: check.name, gid: row.gid, detail: "下载项已变化，请重新检查")
            }
            do { try applyDirectoryCheck(info, dirname: dirname) }
            catch { return .init(.failed, name: check.name, gid: row.gid, detail: "保存下载记录失败") }
            return check
        }
    }

    /// 手动重新关联。外部文件先复制到独立暂存位置，复核原记录后再登记，不覆盖旧目录。
    @discardableResult
    public func relinkDownload(_ gid: Int64, to source: URL, archiveDirectory: URL?) async throws -> DownloadInfo {
        guard let original = infos[gid], let root = location.root else { throw SpiderImportError.downloadLocationUnavailable }
        guard !isImporting, currentGid != gid, !waitList.contains(gid) else {
            throw DownloadConflict("请先暂停下载并等待导入完成")
        }
        activeImports += 1
        defer { activeImports -= 1 }
        let archive = Self.isLocalArchive(original)
        guard let parent = archive ? archiveDirectory : root else { throw SpiderImportError.downloadLocationUnavailable }
        let fm = FileManager.default
        let staging = parent.appendingPathComponent(".relink-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        let db = database
        let (file, total, count) = try await Task.detached(priority: .userInitiated) {
            try Self.prepareRelink(original, source: source, root: root, staging: staging, database: db)
        }.value
        try Task.checkCancellation()
        guard location.root == root, infos[gid] == original, currentGid != gid, !waitList.contains(gid) else {
            throw DownloadConflict("下载项已变化，请重新选择文件")
        }
        var info = original
        info.total = total
        info.finished = count
        info.downloaded = count
        info.legacy = max(0, total - count)
        info.state = total > 0 && total == count ? DownloadInfo.stateFinish : DownloadInfo.stateNone
        let copied = file.deletingLastPathComponent().standardizedFileURL.path == staging.standardizedFileURL.path
        let destination = copied ? parent.appendingPathComponent(file.lastPathComponent, isDirectory: !archive) : file
        if copied { try fm.moveItem(at: file, to: destination) }
        do {
            if archive {
                info.archiveUri = destination.absoluteString
            }
            try applyDirectoryCheck(info, dirname: archive ? nil : destination.lastPathComponent)
        } catch {
            if copied { try? fm.removeItem(at: destination) }
            throw error
        }
        return info
    }

    private nonisolated static func prepareRelink(_ row: DownloadInfo, source: URL, root: URL, staging: URL,
                                                  database: EhDatabase) throws -> (URL, Int, Int) {
        let fm = FileManager.default
        let values = try source.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isSymbolicLink != true else { throw DownloadConflict("不能关联符号链接") }
        let name = "\(row.gid)-\(UUID().uuidString)"
        let dest = staging.appendingPathComponent(name, isDirectory: true)
        let album = isLocalAlbum(row)
        if isLocalArchive(row) {
            guard values.isRegularFile == true else { throw SpiderImportError.invalidArchive("请选择 ZIP 或 CBZ") }
            try SpiderImportError.checkArchiveFormat(source)
            let file = staging.appendingPathComponent(name + "." + source.pathExtension)
            try fm.copyItem(at: source, to: file)
            let snapshot = try inspectArchiveMetadata(file)
            guard extractEhIdentity(from: snapshot) == nil else { throw DownloadConflict("所选压缩包含其他画廊的身份信息") }
            return (file, snapshot.imageCount, snapshot.imageCount)
        }
        if values.isDirectory == true {
            let inRoot = source.deletingLastPathComponent().resolvingSymlinksInPath().path == root.resolvingSymlinksInPath().path
            let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isRegularFileKey]
            let files = try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: Array(keys))
            for file in files where try file.resourceValues(forKeys: keys).isSymbolicLink == true {
                throw DownloadConflict("目录中包含符号链接")
            }
            let hasSpider = files.contains { $0.lastPathComponent == SpiderNaming.spiderInfoFilename }
            if album && !hasSpider {
                let meta = GalleryMetadataWriter.read(in: source)
                guard meta.sidecar?.hasValidEhIdentity != true, meta.comicInfo?.ehIdentity == nil else {
                    throw DownloadConflict("本地相册不能关联到其他画廊")
                }
                let images = files.filter {
                    let name = $0.lastPathComponent
                    return !name.hasPrefix(".") && ImageFiles.isSupportedImageName(name) && ImageFiles.isFile($0)
                }
                    .sorted { NaturalComparator.compare($0.lastPathComponent, $1.lastPathComponent) < 0 }
                guard !images.isEmpty else { throw SpiderImportError.noImages }
                try fm.createDirectory(at: dest, withIntermediateDirectories: false)
                let count = ArchiveExtractor.copyImages(images, to: dest)
                guard count == images.count else { throw SpiderImportError.copyFailed("部分图片无法复制") }
                try? fm.copyItem(at: images[0], to: dest.appendingPathComponent(thumbFilename))
                try SpiderInfo(gid: row.gid, token: localToken, pages: count).write(to: dest.appendingPathComponent(SpiderNaming.spiderInfoFilename))
            } else {
                let si = try checkedDirectory(source, gid: row.gid, token: row.token)
                if inRoot {
                    let dirs = try DownloadDirectoryIndex(root: root, database: database)
                    try dirs.validate(source.lastPathComponent, for: row.gid)
                    let count = try downloadedPages(in: source, total: si.pages)
                    guard count > 0 else { throw SpiderImportError.noImages }
                    return (source, max(0, si.pages), count)
                }
                try fm.createDirectory(at: dest, withIntermediateDirectories: false)
                let metadata = [SpiderNaming.spiderInfoFilename, GallerySidecarMetadata.filename, ComicInfo.filename, thumbFilename]
                for file in files {
                    let base = file.lastPathComponent
                    guard metadata.contains(base) || SpiderNaming.imageIndex(fromFilename: base) != nil else { continue }
                    guard try file.resourceValues(forKeys: keys).isRegularFile == true else { continue }
                    try fm.copyItem(at: file, to: dest.appendingPathComponent(base))
                }
            }
        } else {
            guard !album, values.isRegularFile == true else { throw SpiderImportError.notADirectory }
            let snapshot = try inspectArchiveMetadata(source)
            try validateIdentity(gid: row.gid, token: row.token ?? "", spider: snapshot.spiderInfo,
                                 sidecar: snapshot.sidecar, comic: snapshot.comicInfo)
            try snapshot.validatePageCount()
            let archive = try ArchiveSource.openArchive(source)
            try fm.createDirectory(at: dest, withIntermediateDirectories: false)
            for (i, entry) in ArchiveSource.imageEntryPaths(of: archive).enumerated() {
                let ext = ImageFiles.imageExtension(ofFilename: entry.path)
                let dst = dest.appendingPathComponent(SpiderNaming.imageFilename(index: i, extension: ext))
                _ = try archive.extract(entry, to: dst)
            }
            var si = snapshot.spiderInfo ?? SpiderInfo(gid: row.gid, token: row.token)
            si.pages = snapshot.imageCount
            if let sidecar = snapshot.sidecar {
                try sidecar.encodeJSON().write(to: dest.appendingPathComponent(GallerySidecarMetadata.filename))
            }
            if let comic = snapshot.comicInfo {
                try comic.toXMLData().write(to: dest.appendingPathComponent(ComicInfo.filename))
            }
            try si.write(to: dest.appendingPathComponent(SpiderNaming.spiderInfoFilename))
        }
        let si = try checkedDirectory(dest, gid: row.gid, token: row.token)
        let count = try downloadedPages(in: dest, total: si.pages)
        guard count > 0 else { throw SpiderImportError.noImages }
        return (dest, max(0, si.pages), count)
    }

    public nonisolated static func checkedDirectory(_ dir: URL, gid: Int64, token: String?) throws -> SpiderInfo {
        guard let token, !token.isEmpty else { throw DownloadConflict("原记录缺少令牌") }
        let meta = try recoveryMetadata(in: dir)
        let spider = meta.spider
        guard spider != nil || meta.sidecar?.hasValidEhIdentity == true || meta.comicInfo?.ehIdentity != nil else {
            throw SpiderImportError.copyFailed("缺少画廊元数据")
        }
        try validateIdentity(gid: gid, token: token, spider: spider, sidecar: meta.sidecar, comic: meta.comicInfo)
        let pages = spider?.pages ?? meta.sidecar?.pages ?? meta.comicInfo?.pageCount ?? 0
        guard pages >= 0, pages <= SpiderInfo.maxPages else { throw DownloadConflict("元数据中的总页数无效") }
        return spider ?? SpiderInfo(gid: gid, token: token, pages: pages)
    }

    /// 校验尚未写出 `.ehviewer`/伴生元数据的目录是否只包含安全的下载残片（空目录、规范图片页、临时文件、`.thumb`、`.DS_Store`）。
    /// 仅在目录已明确登记于 `DOWNLOAD_DIRNAME` 时用于安全删除，绝不触碰含符号链接、子目录、元数据文件或未知用户文件的目录。
    public nonisolated static func isRemovableUnfinishedDirectory(_ dir: URL) -> Bool {
        let dirKeys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let dirValues = try? dir.resourceValues(forKeys: dirKeys),
              dirValues.isDirectory == true, dirValues.isSymbolicLink != true else { return false }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: Array(keys)
        ) else { return false }
        let metadataNames: Set<String> = [
            SpiderNaming.spiderInfoFilename,
            GallerySidecarMetadata.filename,
            ComicInfo.filename,
        ]
        for file in entries {
            guard let values = try? file.resourceValues(forKeys: keys),
                  values.isRegularFile == true, values.isSymbolicLink != true else { return false }
            let name = file.lastPathComponent
            if metadataNames.contains(name) { return false }
            if SpiderNaming.imageIndex(fromFilename: name) != nil { continue }
            if name == thumbFilename || name == ".DS_Store" || name.hasPrefix(".tmp-") || name.hasSuffix(".tmp") {
                continue
            }
            return false
        }
        return true
    }
}
