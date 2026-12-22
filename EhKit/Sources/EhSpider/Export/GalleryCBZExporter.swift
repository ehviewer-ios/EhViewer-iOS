import EhCore
import EhStorage
import Foundation
import ZIPFoundation

/// 标准无压缩（STORE）`.cbz` 导出选项
public struct CBZExportOptions: Sendable, Hashable {
    /// 文件命名方式（默认 `[作者] 标题.cbz`）
    public var naming: CBZExportNaming
    /// 批量导出到目录时是否按下载标签建立子目录
    public var groupByLabel: Bool
    /// 是否优先使用日文标题
    public var preferJapaneseTitle: Bool
    /// 用于生成 `<Web>` 的站点
    public var site: EhSite
    /// 是否保留 `.ehviewer`（便于兼容 Android / iOS 恢复）
    public var includeSpiderInfo: Bool

    public init(
        naming: CBZExportNaming = .artistTitle,
        groupByLabel: Bool = true,
        preferJapaneseTitle: Bool = false,
        site: EhSite = .e,
        includeSpiderInfo: Bool = true
    ) {
        self.naming = naming
        self.groupByLabel = groupByLabel
        self.preferJapaneseTitle = preferJapaneseTitle
        self.site = site
        self.includeSpiderInfo = includeSpiderInfo
    }
}

/// 批量导出项输入
public struct CBZExportItem: Sendable {
    public let info: DownloadInfo
    /// 画廊目录 URL（普通下载 / 本地相册），或已有压缩包 URL（`isArchive == true`）
    public let sourceURL: URL
    public let isArchive: Bool
    public let tags: GalleryTags?

    public init(info: DownloadInfo, sourceURL: URL, isArchive: Bool = false, tags: GalleryTags? = nil) {
        self.info = info
        self.sourceURL = sourceURL
        self.isArchive = isArchive
        self.tags = tags
    }
}

/// 批量导出实时进度
public struct CBZExportProgress: Sendable, Hashable {
    public let current: Int
    public let total: Int
    public let currentTitle: String

    public init(current: Int, total: Int, currentTitle: String) {
        self.current = current
        self.total = total
        self.currentTitle = currentTitle
    }
}

/// 批量导出汇总
public struct CBZExportSummary: Sendable, Hashable {
    public var exported: Int = 0
    public var cancelled: Bool = false
    public var failures: [String] = []
    public var exportedURLs: [URL] = []

    public init(exported: Int = 0, cancelled: Bool = false, failures: [String] = [], exportedURLs: [URL] = []) {
        self.exported = exported
        self.cancelled = cancelled
        self.failures = failures
        self.exportedURLs = exportedURLs
    }
}

/// 画廊 `.cbz` 导出器（STORE 无压缩模式 + `ComicInfo.xml` + `eh-metadata.json`）。
///
/// 先在本地临时目录写完单本 `.cbz`，再写入最终目标位置（便于直接导出到 SMB / 外接盘，且峰值仅占单本临时空间）。
public enum GalleryCBZExporter {
    /// 计算单本导出的推荐文件名（不含目录）
    public static func recommendedFilename(
        for info: DownloadInfo,
        tags: GalleryTags?,
        options: CBZExportOptions
    ) -> String {
        let sidecar = GallerySidecarMetadata(
            info: info.galleryInfo,
            pages: info.total,
            downloadLabel: info.label,
            downloadTime: info.time,
            namespacedTags: tags?.namespacedTags ?? [],
            site: options.site,
            translation: nil
        )
        return CBZExportNaming.filename(
            naming: options.naming,
            gid: info.gid,
            title: info.title,
            titleJpn: info.titleJpn,
            preferJapanese: options.preferJapaneseTitle,
            artistOrGroup: sidecar.primaryArtistOrGroup
        )
    }

    /// 导出单本画廊到指定目标文件路径（支持覆盖同名目标）。
    @discardableResult
    public static func exportItem(
        _ item: CBZExportItem,
        to destinationURL: URL,
        options: CBZExportOptions = CBZExportOptions(),
        translation: TagTranslation? = nil,
        tempDirectory: URL = FileManager.default.temporaryDirectory,
        fileManager: FileManager = .default
    ) throws -> URL {
        try fileManager.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        let stagingURL = tempDirectory.appendingPathComponent("cbz-\(item.info.gid)-\(UUID().uuidString).cbz")
        defer { try? fileManager.removeItem(at: stagingURL) }

        if item.isArchive {
            try buildCBZFromArchive(item, stagingURL: stagingURL, options: options,
                                    translation: translation, fileManager: fileManager)
        } else {
            try buildCBZFromDirectory(item, stagingURL: stagingURL, options: options,
                                      translation: translation, fileManager: fileManager)
        }

        let parent = destinationURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        if fileManager.fileExists(atPath: destinationURL.path) {
            try fileManager.removeItem(at: destinationURL)
        }
        // 同卷用 moveItem 零拷贝；跨卷（如 SMB / 外接盘）自动回退 copyItem
        do {
            try fileManager.moveItem(at: stagingURL, to: destinationURL)
        } catch {
            try fileManager.copyItem(at: stagingURL, to: destinationURL)
        }
        return destinationURL
    }

    /// 批量导出多本画廊到目标目录（支持取消、进度回调、按下载标签分文件夹、重名去重）。
    public static func exportBatch(
        items: [CBZExportItem],
        to directoryURL: URL,
        options: CBZExportOptions = CBZExportOptions(),
        translation: TagTranslation? = nil,
        tempDirectory: URL = FileManager.default.temporaryDirectory,
        onProgress: (@Sendable (CBZExportProgress) -> Void)? = nil
    ) async -> CBZExportSummary {
        var summary = CBZExportSummary()
        let total = items.count
        guard total > 0 else { return summary }

        // 若所有项都没有自定义标签，即使开启 groupByLabel 也不额外套一层“默认”目录
        let hasAnyCustomLabel = items.contains { !($0.info.label?.isEmpty ?? true) }
        let useSubfolders = options.groupByLabel && hasAnyCustomLabel
        let fm = FileManager.default

        for (idx, item) in items.enumerated() {
            if Task.isCancelled {
                summary.cancelled = true
                break
            }
            let displayTitle = SpiderNaming.suitableTitle(item.info.galleryInfo, preferJapanese: options.preferJapaneseTitle)
                ?? "画廊 \(item.info.gid)"
            onProgress?(CBZExportProgress(current: idx + 1, total: total, currentTitle: displayTitle))

            do {
                let targetDir: URL
                if useSubfolders {
                    let rawFolder = (item.info.label?.isEmpty == false) ? item.info.label! : "默认"
                    let folderName = sanitizedFolderName(rawFolder)
                    targetDir = directoryURL.appendingPathComponent(folderName, isDirectory: true)
                    try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
                } else {
                    targetDir = directoryURL
                }

                let baseFilename = recommendedFilename(for: item.info, tags: item.tags, options: options)
                let finalName = CBZExportNaming.deduplicatedFilename(baseFilename: baseFilename, gid: item.info.gid) { name in
                    fm.fileExists(atPath: targetDir.appendingPathComponent(name).path)
                }
                let destination = targetDir.appendingPathComponent(finalName)
                let written = try exportItem(
                    item,
                    to: destination,
                    options: options,
                    translation: translation,
                    tempDirectory: tempDirectory,
                    fileManager: fm
                )
                summary.exported += 1
                summary.exportedURLs.append(written)
            } catch {
                summary.failures.append("\(displayTitle)（\(SpiderMessages.readable(error))）")
            }
        }
        return summary
    }

    // MARK: - 内部打包（STORE 无压缩）

    private static func buildCBZFromDirectory(
        _ item: CBZExportItem,
        stagingURL: URL,
        options: CBZExportOptions,
        translation: TagTranslation?,
        fileManager: FileManager
    ) throws {
        let dir = item.sourceURL
        guard ImageFiles.isDirectory(dir, fileManager: fileManager) else {
            throw SpiderImportError.notADirectory
        }
        // 下载总页数不入库，重启后从 .ehviewer 取回。普通相册没有原生页码约束。
        let images: [URL]
        let file = dir.appendingPathComponent(SpiderNaming.spiderInfoFilename)
        let native = item.info.archiveUri == nil && item.info.token != DownloadManager.localToken
        let total = native ? max(item.info.total, SpiderInfo.read(contentsOf: file, includePTokens: false)?.pages ?? 0) : 0
        if total > 0 {
            let pages = try DownloadManager.downloadPageFiles(in: dir, total: total, fileManager: fileManager)
            guard pages.files.count == total else {
                throw SpiderImportError.conflict("缺少第 \(pages.missing.map(String.init).joined(separator: "、")) 页")
            }
            images = (0..<total).compactMap { pages.files[$0] }
        } else {
            images = GalleryMetadataWriter.orderedImageFiles(in: dir, fileManager: fileManager)
        }
        guard !images.isEmpty else { throw SpiderImportError.noImages }

        // 先顺手把最新伴生元数据同步回原画廊目录，再写入 CBZ
        let built: (sidecar: GallerySidecarMetadata, comicInfo: ComicInfo)
        if let written = try? GalleryMetadataWriter.write(
            info: item.info,
            tags: item.tags,
            pages: images.count,
            to: dir,
            site: options.site,
            preferJapanese: options.preferJapaneseTitle,
            translation: translation,
            fileManager: fileManager
        ) {
            built = written
        } else {
            built = GalleryMetadataWriter.makeMetadata(
                info: item.info,
                tags: item.tags,
                pages: images.count,
                site: options.site,
                preferJapanese: options.preferJapaneseTitle,
                translation: translation
            )
        }

        let archive = try Archive(url: stagingURL, accessMode: .create)
        for (idx, imageURL) in images.enumerated() {
            let ext = ImageFiles.imageExtension(ofFilename: imageURL.lastPathComponent)
            let entryName = SpiderNaming.imageFilename(index: idx, extension: ext)
            try archive.addEntry(with: entryName, fileURL: imageURL, compressionMethod: .none)
        }

        try addDataEntry(archive, path: ComicInfo.filename, data: built.comicInfo.toXMLData())
        try addDataEntry(archive, path: GallerySidecarMetadata.filename, data: try built.sidecar.encodeJSON())

        if options.includeSpiderInfo {
            let siURL = dir.appendingPathComponent(SpiderNaming.spiderInfoFilename)
            if fileManager.fileExists(atPath: siURL.path) {
                try archive.addEntry(with: SpiderNaming.spiderInfoFilename, fileURL: siURL, compressionMethod: .none)
            }
        }
    }

    private static func buildCBZFromArchive(
        _ item: CBZExportItem,
        stagingURL: URL,
        options: CBZExportOptions,
        translation: TagTranslation?,
        fileManager: FileManager
    ) throws {
        let srcArchive = try ArchiveSource.openArchive(item.sourceURL)
        let imageEntries = ArchiveSource.imageEntryPaths(of: srcArchive)
        guard !imageEntries.isEmpty else { throw SpiderImportError.noImages }

        let built = GalleryMetadataWriter.makeMetadata(
            info: item.info,
            tags: item.tags,
            pages: imageEntries.count,
            site: options.site,
            preferJapanese: options.preferJapaneseTitle,
            translation: translation
        )

        let dstArchive = try Archive(url: stagingURL, accessMode: .create)
        let scratch = stagingURL.deletingLastPathComponent()
            .appendingPathComponent("extract-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: scratch) }

        for (idx, entry) in imageEntries.enumerated() {
            let ext = ImageFiles.imageExtension(ofFilename: entry.path)
            let entryName = SpiderNaming.imageFilename(index: idx, extension: ext)
            let extracted = scratch.appendingPathComponent(entryName)
            _ = try srcArchive.extract(entry, to: extracted)
            try dstArchive.addEntry(with: entryName, fileURL: extracted, compressionMethod: .none)
            try? fileManager.removeItem(at: extracted)
        }

        try addDataEntry(dstArchive, path: ComicInfo.filename, data: built.comicInfo.toXMLData())
        try addDataEntry(dstArchive, path: GallerySidecarMetadata.filename, data: try built.sidecar.encodeJSON())
    }

    private static func addDataEntry(_ archive: Archive, path: String, data: Data) throws {
        try archive.addEntry(
            with: path,
            type: .file,
            uncompressedSize: Int64(data.count),
            compressionMethod: .none
        ) { position, size in
            let start = Int(position)
            let end = min(start + size, data.count)
            return data.subdata(in: start..<end)
        }
    }

    private static func sanitizedFolderName(_ raw: String) -> String {
        var name = SpiderNaming.sanitizeFilename(raw)
        while name.hasPrefix(".") { name.removeFirst() }
        return name.isEmpty ? "默认" : name
    }
}
