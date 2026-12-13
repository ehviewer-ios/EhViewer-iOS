import EhCore
import EhStorage
import Foundation

/// 下载画廊封面持久化存储（`<画廊目录>/.thumb`）。
/// 对应 Android `ui/scene/download/part/ThumbDataContainer.kt`。
///
/// - 只保存实际画廊封面图片字节，不用正文首图兜底，避免封面与站点展示不一致。
/// - 写入前校验图片文件头，且仅在目标画廊目录已存在时原子落盘，绝不创建孤立目录。
public enum DownloadThumbStore {
    /// 画廊目录中的封面文件名（与 Android `.thumb` 一致）
    public static let filename = DownloadManager.thumbFilename

    /// 画廊目录内的 `.thumb` 路径（不检查是否存在）
    public static func thumbURL(in galleryDirectory: URL) -> URL {
        galleryDirectory.appendingPathComponent(filename)
    }

    /// 判断字节是否为有效图片（JPEG / PNG / GIF / WebP / AVIF / HEIF），过滤空数据与 HTML 错误页
    public static func isValidImageData(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        if ImageFiles.sniffExtension(data) != nil { return true }
        return isISOBMFFImageHeader(data)
    }

    /// 检查目录中是否已存在非空且文件头合法的 `.thumb`（仅读取前 16 字节）
    public static func hasValidThumb(in galleryDirectory: URL, fileManager: FileManager = .default) -> Bool {
        let url = thumbURL(in: galleryDirectory)
        guard ImageFiles.isFile(url, fileManager: fileManager),
              ImageFiles.fileSize(url, fileManager: fileManager) > 0,
              let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        let head = (try? h.read(upToCount: 16)) ?? Data()
        return isValidImageData(head)
    }

    /// 读取已落盘的合法 `.thumb` 字节；不存在或内容损坏时返回 nil
    public static func readValidData(at thumbURL: URL, fileManager: FileManager = .default) -> Data? {
        guard ImageFiles.isFile(thumbURL, fileManager: fileManager),
              let data = try? Data(contentsOf: thumbURL),
              isValidImageData(data) else { return nil }
        return data
    }

    /// 校验图片字节合法且父目录已存在时原子写入 `.thumb`。写入成功返回 true
    @discardableResult
    public static func writeIfValid(_ data: Data, to thumbURL: URL, fileManager: FileManager = .default) -> Bool {
        guard isValidImageData(data) else { return false }
        let dir = thumbURL.deletingLastPathComponent()
        guard ImageFiles.isDirectory(dir, fileManager: fileManager) else { return false }
        do {
            try data.write(to: thumbURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// 解析已下载画廊的 `.thumb` 路径（目标文件不必已存在，但画廊目录必须已存在）。
    ///
    /// 先经 SQLite 主键校验该 gid 在下载列表中且非本地压缩包，避免浏览在线列表时扫描下载根目录。
    public static func resolveThumbURL(
        gid: Int64,
        location: DownloadLocation,
        database: EhDatabase,
        fileManager: FileManager = .default
    ) -> URL? {
        guard gid > 0,
              let info = try? database.downloadInfo(gid: gid),
              !DownloadManager.isLocalArchive(info),
              let dir = location.existingGalleryDownloadDir(gid: gid),
              ImageFiles.isDirectory(dir, fileManager: fileManager) else { return nil }
        return thumbURL(in: dir)
    }

    /// 检测 AVIF / HEIF 等 ISO BMFF 图片文件头（bytes 4..<8 为 "ftyp"）
    private static func isISOBMFFImageHeader(_ data: Data) -> Bool {
        guard data.count >= 12 else { return false }
        let bytes = [UInt8](data.prefix(12))
        // "ftyp"
        guard bytes[4] == 0x66, bytes[5] == 0x74, bytes[6] == 0x79, bytes[7] == 0x70 else { return false }
        guard let brand = String(bytes: bytes[8..<12], encoding: .ascii) else { return false }
        switch brand {
        case "avif", "avis", "heic", "heix", "hevc", "hevx", "mif1", "msf1":
            return true
        default:
            return false
        }
    }
}
