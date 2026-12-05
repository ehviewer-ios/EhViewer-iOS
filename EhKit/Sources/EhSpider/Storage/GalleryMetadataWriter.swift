import EhCore
import EhStorage
import Foundation

/// 画廊伴生元数据（`ComicInfo.xml` + `eh-metadata.json`）读写工具。
public enum GalleryMetadataWriter {
    /// 推断画廊页数：优先传入值，其次目录 `.ehviewer` 的 pages，最后统计目录内图片数
    public static func inferPageCount(in dir: URL, preferred: Int? = nil, fileManager: FileManager = .default) -> Int {
        if let preferred, preferred > 0 { return preferred }
        let siURL = dir.appendingPathComponent(SpiderNaming.spiderInfoFilename)
        if let si = SpiderInfo.read(contentsOf: siURL, includePTokens: false), si.pages > 0 {
            return si.pages
        }
        return orderedImageFiles(in: dir, fileManager: fileManager).count
    }

    /// 列出目录中的画廊图片文件（优先按规范 `%08d.ext` 排序，否则按自然序排序；忽略 `.thumb` 与隐藏文件）
    public static func orderedImageFiles(in dir: URL, fileManager: FileManager = .default) -> [URL] {
        guard let children = try? fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isRegularFileKey]) else {
            return []
        }
        var indexed: [(Int, URL)] = []
        var fallback: [URL] = []
        for url in children {
            let name = url.lastPathComponent
            if name.hasPrefix(".") { continue }
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            if let idx = SpiderNaming.imageIndex(fromFilename: name) {
                indexed.append((idx, url))
            } else if ImageFiles.isSupportedImageName(name) {
                fallback.append(url)
            }
        }
        if !indexed.isEmpty {
            return indexed.sorted { $0.0 < $1.0 }.map(\.1)
        }
        return fallback.sorted { NaturalComparator.compare($0.lastPathComponent, $1.lastPathComponent) < 0 }
    }

    /// 构造伴生元数据（JSON + ComicInfo）
    public static func makeMetadata(
        info: DownloadInfo,
        tags: GalleryTags?,
        pages: Int,
        site: EhSite = .e,
        preferJapanese: Bool = false,
        translation: TagTranslation? = nil
    ) -> (sidecar: GallerySidecarMetadata, comicInfo: ComicInfo) {
        let namespaced = tags?.namespacedTags ?? []
        let sidecar = GallerySidecarMetadata(
            info: info.galleryInfo,
            pages: pages,
            downloadLabel: info.label,
            downloadTime: info.time,
            namespacedTags: namespaced,
            site: site,
            translation: translation
        )
        let comic = ComicInfo(from: sidecar, preferJapanese: preferJapanese)
        return (sidecar, comic)
    }

    /// 将 `ComicInfo.xml` 与 `eh-metadata.json` 原子写入画廊目录
    @discardableResult
    public static func write(
        info: DownloadInfo,
        tags: GalleryTags?,
        pages: Int? = nil,
        to dir: URL,
        site: EhSite = .e,
        preferJapanese: Bool = false,
        translation: TagTranslation? = nil,
        fileManager: FileManager = .default
    ) throws -> (sidecar: GallerySidecarMetadata, comicInfo: ComicInfo) {
        guard ImageFiles.isDirectory(dir, fileManager: fileManager) else {
            throw SpiderImportError.notADirectory
        }
        let resolvedPages = inferPageCount(in: dir, preferred: pages ?? (info.total > 0 ? info.total : nil), fileManager: fileManager)
        let built = makeMetadata(
            info: info,
            tags: tags,
            pages: resolvedPages,
            site: site,
            preferJapanese: preferJapanese,
            translation: translation
        )
        let jsonData = try built.sidecar.encodeJSON()
        let xmlData = built.comicInfo.toXMLData()
        try jsonData.write(to: dir.appendingPathComponent(GallerySidecarMetadata.filename), options: .atomic)
        try xmlData.write(to: dir.appendingPathComponent(ComicInfo.filename), options: .atomic)
        return built
    }

    /// 检查目录中是否已存在两份伴生元数据
    public static func hasSidecarMetadata(in dir: URL, fileManager: FileManager = .default) -> Bool {
        fileManager.fileExists(atPath: dir.appendingPathComponent(GallerySidecarMetadata.filename).path)
            && fileManager.fileExists(atPath: dir.appendingPathComponent(ComicInfo.filename).path)
    }

    /// 从目录读取伴生元数据（优先 `eh-metadata.json`，补充/回退 `ComicInfo.xml`）
    public static func read(in dir: URL) -> (sidecar: GallerySidecarMetadata?, comicInfo: ComicInfo?) {
        let sidecar: GallerySidecarMetadata?
        if let data = try? Data(contentsOf: dir.appendingPathComponent(GallerySidecarMetadata.filename)) {
            sidecar = try? GallerySidecarMetadata.decodeJSON(data)
        } else {
            sidecar = nil
        }
        let comic: ComicInfo?
        if let data = try? Data(contentsOf: dir.appendingPathComponent(ComicInfo.filename)) {
            comic = ComicInfo.parse(data: data)
        } else {
            comic = nil
        }
        return (sidecar, comic)
    }
}
