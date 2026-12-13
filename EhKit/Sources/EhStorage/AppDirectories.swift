import Foundation

/// 应用目录。对应 Android `AppConfig.java` 的目录逻辑（及 `EhApplication` / `SpiderDen` 中的缓存目录）。
///
/// | Android                                  | iOS                                   |
/// |------------------------------------------|---------------------------------------|
/// | 外部存储 `EhViewer/download`（默认下载）    | `Documents/download`                  |
/// | 外部存储 `EhViewer/{temp,archiver,image,parse_error,logcat,data,crash}` | `Documents/<同名>` |
/// | `cacheDir/{temp,archiver}`               | `Caches/{temp,archiver}`              |
/// | `cacheDir/image`（阅读图片缓存）           | `Caches/image`                        |
/// | `cacheDir/thumb`（缩略图缓存）             | `Caches/thumb`                        |
/// | `cacheDir/spider_info`                   | `Caches/spider_info`                  |
/// | `cacheDir/http_cache`                    | `Caches/http_cache`                   |
/// | `filesDir/<name>`（如 tag-translations）  | `Application Support/<name>`          |
/// | `databases/eh.db`                        | `Application Support/eh.db`           |
///
/// 所有 `xxxDir` 访问时自动创建目录（对应 `FileUtils.ensureDirectory`），创建失败返回 nil。
public struct AppDirectories: Sendable {
    public static let download = "download"
    public static let archive = "archive"
    public static let temp = "temp"
    public static let archiver = "archiver"
    public static let image = "image"
    public static let parseError = "parse_error"
    public static let logcat = "logcat"
    public static let data = "data"
    public static let crash = "crash"
    public static let thumb = "thumb"
    public static let spiderInfo = "spider_info"
    public static let httpCache = "http_cache"

    /// 用户可见的数据根（Files App 中可见，对应 Android 外部存储 `EhViewer/`）
    public let documents: URL
    /// 可被系统清理的缓存根（对应 Android `getCacheDir()`）
    public let caches: URL
    /// 应用私有数据根（对应 Android `getFilesDir()` / `databases/`）
    public let applicationSupport: URL

    public init(documents: URL, caches: URL, applicationSupport: URL) {
        self.documents = documents
        self.caches = caches
        self.applicationSupport = applicationSupport
    }

    /// App 沙盒中的标准目录
    public static func standard(fileManager: FileManager = .default) -> AppDirectories {
        func dir(_ d: FileManager.SearchPathDirectory) -> URL {
            fileManager.urls(for: d, in: .userDomainMask).first ?? fileManager.temporaryDirectory
        }
        return AppDirectories(documents: dir(.documentDirectory), caches: dir(.cachesDirectory),
                              applicationSupport: dir(.applicationSupportDirectory))
    }

    /// 以一个根目录构造（测试用）：root/Documents、root/Caches、root/Application Support
    public init(root: URL) {
        self.init(documents: root.appendingPathComponent("Documents", isDirectory: true),
                  caches: root.appendingPathComponent("Caches", isDirectory: true),
                  applicationSupport: root.appendingPathComponent("Application Support", isDirectory: true))
    }

    // MARK: - 下载与归档路径（不创建目录，供迁移与检测使用）

    public var publicDownloadDirURL: URL { documents.appendingPathComponent(Self.download, isDirectory: true) }
    public var privateDownloadDirURL: URL { applicationSupport.appendingPathComponent(Self.download, isDirectory: true) }
    public var publicArchiveDirURL: URL { documents.appendingPathComponent(Self.archive, isDirectory: true) }
    public var privateArchiveDirURL: URL { applicationSupport.appendingPathComponent(Self.archive, isDirectory: true) }

    /// 私有下载目录（Application Support/download，“文件”App 不可见，自动排除 iCloud 备份）
    public var privateDownloadDir: URL? {
        guard let url = Self.ensure(privateDownloadDirURL) else { return nil }
        Self.setExcludedFromBackup(url, excluded: true)
        return url
    }

    /// 私有导入压缩包目录（Application Support/archive，自动排除 iCloud 备份）
    public var privateArchiveDir: URL? {
        guard let url = Self.ensure(privateArchiveDirURL) else { return nil }
        Self.setExcludedFromBackup(url, excluded: true)
        return url
    }

    /// 公开导入压缩包目录（Documents/archive，“文件”App 可见）
    public var publicArchiveDir: URL? { Self.ensure(publicArchiveDirURL) }

    /// 根据隐私设置返回生效的下载根目录
    public func downloadDir(hidden: Bool) -> URL? {
        hidden ? privateDownloadDir : defaultDownloadDir
    }

    /// 根据隐私设置返回生效的导入压缩包目录
    public func archiveDir(hidden: Bool) -> URL? {
        hidden ? privateArchiveDir : publicArchiveDir
    }

    /// 标记目录是否排除系统（iCloud / 整机）备份
    public static func setExcludedFromBackup(_ url: URL, excluded: Bool = true) {
        #if os(iOS) || os(macOS) || os(tvOS) || os(watchOS)
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = excluded
        try? target.setResourceValues(values)
        #endif
    }

    // MARK: - 用户可见目录（对应 getDirInExternalAppDir）

    /// 默认下载根目录。对应 `getDefaultDownloadDir`
    public var defaultDownloadDir: URL? { Self.ensure(documents.appendingPathComponent(Self.download, isDirectory: true)) }
    public var externalTempDir: URL? { Self.ensure(documents.appendingPathComponent(Self.temp, isDirectory: true)) }
    public var externalArchiverDir: URL? { Self.ensure(documents.appendingPathComponent(Self.archiver, isDirectory: true)) }
    /// 保存的图片。对应 `getExternalImageDir`
    public var externalImageDir: URL? { Self.ensure(documents.appendingPathComponent(Self.image, isDirectory: true)) }
    public var externalParseErrorDir: URL? { parseErrorDirectory(create: true) }
    public var externalLogcatDir: URL? { Self.ensure(documents.appendingPathComponent(Self.logcat, isDirectory: true)) }
    /// 数据导出目录。对应 `getExternalDataDir`
    public var externalDataDir: URL? { Self.ensure(documents.appendingPathComponent(Self.data, isDirectory: true)) }
    public var externalCrashDir: URL? { Self.ensure(documents.appendingPathComponent(Self.crash, isDirectory: true)) }

    // MARK: - 缓存目录

    /// 对应 `getTempDir`（cacheDir/temp）
    public var tempDir: URL? { Self.ensure(caches.appendingPathComponent(Self.temp, isDirectory: true)) }
    /// 对应 `getArchiverDir`（cacheDir/archiver）
    public var archiverDir: URL? { Self.ensure(caches.appendingPathComponent(Self.archiver, isDirectory: true)) }
    /// 阅读图片磁盘缓存（SpiderDen sCache）
    public var imageCacheDir: URL? { Self.ensure(caches.appendingPathComponent(Self.image, isDirectory: true)) }
    public var thumbCacheDir: URL? { Self.ensure(caches.appendingPathComponent(Self.thumb, isDirectory: true)) }
    /// `.ehviewer` 缓存（EhApplication mSpiderInfoCache）
    public var spiderInfoCacheDir: URL? { Self.ensure(caches.appendingPathComponent(Self.spiderInfo, isDirectory: true)) }
    public var httpCacheDir: URL? { Self.ensure(caches.appendingPathComponent(Self.httpCache, isDirectory: true)) }

    // MARK: - 私有数据

    /// 对应 `getFilesDir(name)`
    public func filesDir(_ name: String) -> URL? {
        Self.ensure(applicationSupport.appendingPathComponent(name, isDirectory: true))
    }

    /// 数据库文件路径（Application Support/eh.db），会确保父目录存在
    public var databaseURL: URL {
        _ = Self.ensure(applicationSupport)
        return applicationSupport.appendingPathComponent(EhDatabase.defaultFilename)
    }

    // MARK: - 工具

    /// 对应 `createTempFile`：在 tempDir 下生成一个不存在的文件路径（不创建文件）
    public func createTempFile(extension ext: String? = nil) -> URL? {
        guard let dir = tempDir else { return nil }
        let name = UUID().uuidString + (ext.map { ".\($0)" } ?? "")
        return dir.appendingPathComponent(name)
    }

    // MARK: - 解析错误页面

    // 避免启动清理在创建目录和写入文件之间删除空目录。
    private static let parseErrorLock = NSLock()
    private static let parseErrorFilename: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd-HH-mm-ss-SSS'.txt'"
        return f
    }()

    /// 清理时不能创建公开目录，也不能跟随用户放入的符号链接。
    private func parseErrorDirectory(create: Bool, fileManager: FileManager = .default) -> URL? {
        let dir = documents.appendingPathComponent(Self.parseError, isDirectory: true)
        if let attributes = try? fileManager.attributesOfItem(atPath: dir.path) {
            return attributes[.type] as? FileAttributeType == .typeDirectory ? dir : nil
        }
        return create ? Self.ensure(dir, fileManager: fileManager) : nil
    }

    /// 解析错误时保存页面正文。对应 `saveParseErrorBody`（文件名为可读时间）
    @discardableResult
    public func saveParseErrorBody(_ body: String, now: Date = Date()) -> URL? {
        guard !body.isEmpty else { return nil }
        Self.parseErrorLock.lock()
        defer { Self.parseErrorLock.unlock() }
        guard let dir = externalParseErrorDir else { return nil }
        let url = dir.appendingPathComponent(Self.parseErrorFilename.string(from: now))
        do {
            try Data(body.utf8).write(to: url, options: .withoutOverwriting)
            return url
        } catch {
            _ = rmdir(dir.path)
            return nil
        }
    }

    /// 对应 `deleteOldParseErrorFiles`：只清理超过 3 天的解析错误文件和遗留空目录。
    public func deleteOldParseErrorFiles(now: Date = Date(), fileManager: FileManager = .default) {
        Self.parseErrorLock.lock()
        defer { Self.parseErrorLock.unlock() }
        guard let dir = parseErrorDirectory(create: false, fileManager: fileManager),
              let names = try? fileManager.contentsOfDirectory(atPath: dir.path) else { return }
        let threshold = now.addingTimeInterval(-3 * 24 * 60 * 60)
        for name in names {
            // 文件名必须能按写入格式原样还原。保留用户放入的其他文件。
            guard let date = Self.parseErrorFilename.date(from: name),
                  Self.parseErrorFilename.string(from: date) == name else { continue }
            let url = dir.appendingPathComponent(name)
            guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let modified = attributes[.modificationDate] as? Date,
                  modified < threshold else { continue }
            _ = unlink(url.path)
        }
        // rmdir 只删除空目录，即使清理期间有新文件写入也不会递归删除。
        _ = rmdir(dir.path)
    }

    // MARK: - 目录创建

    /// 对应 `FileUtils.ensureDirectory`：目录存在或创建成功返回 url；同名文件存在返回 nil
    static func ensure(_ url: URL, fileManager: FileManager = .default) -> URL? {
        var isDir: ObjCBool = false
        if fileManager.fileExists(atPath: url.path, isDirectory: &isDir) {
            return isDir.boolValue ? url : nil
        }
        do {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        } catch {
            return nil
        }
    }
}
