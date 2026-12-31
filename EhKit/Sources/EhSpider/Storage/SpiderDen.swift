import EhStorage
import Foundation

/// 加载模式。对应 `SpiderQueen.MODE_READ / MODE_DOWNLOAD`
public enum LoaderMode: Int, Sendable, Hashable {
    case read = 0
    case download = 1
}

/// 下载根目录 + gid→目录名映射。对应 `SpiderDen` 的静态方法（`findDownloadDirname` / `getGalleryDownloadDir` 等）
public struct DownloadLocation: Sendable {
    /// 下载根目录（对应 `Settings.getDownloadLocation()`）；nil 表示不可用
    public var root: URL?
    public var database: EhDatabase?
    /// 新建目录名时是否优先日文标题（`Settings.getShowJpnTitle`）
    public var preferJapaneseTitle: Bool

    public init(root: URL?, database: EhDatabase?, preferJapaneseTitle: Bool = false) {
        self.root = root
        self.database = database
        self.preferJapaneseTitle = preferJapaneseTitle
    }

    /// 对应 `findDownloadDirname`：先查数据库（sanitize 后写回），再扫描根目录中 "gid-" 开头且名字最长的子目录
    public func findDownloadDirname(gid: Int64) -> String? {
        if let stored = try? database?.downloadDirname(gid: gid) {
            let dirname = SpiderNaming.sanitizeFilename(stored)
            if Self.isSafeDirname(dirname) {
                if dirname != stored { try? database?.putDownloadDirname(gid: gid, dirname: dirname) }
                return dirname
            }
        }
        // 名称匹配只供读取。写回猜测结果会让后续删除误以为用户已明确选中某个目录。
        guard let root, let found = SpiderNaming.findExistingDirname(gid: gid, in: root),
              Self.isSafeDirname(found) else { return nil }
        return found
    }

    private static func isSafeDirname(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".."
            && !name.contains("/") && !name.contains("\\") && !name.contains("\0")
    }

    /// 对应 `getExistingGalleryDownloadDir`：已知（数据库或已存在）的目录；不创建、不登记新名字
    public func existingGalleryDownloadDir(gid: Int64) -> URL? {
        guard let root, let dirname = findDownloadDirname(gid: gid) else { return nil }
        return root.appendingPathComponent(dirname, isDirectory: true)
    }

    /// 对应 `getGalleryDownloadDir`：找不到时生成 "gid-标题" 并登记到数据库（不创建目录）
    public func galleryDownloadDir(for info: GalleryInfo) -> URL? {
        guard let root else { return nil }
        var dirname = findDownloadDirname(gid: info.gid)
        if dirname == nil {
            let name = SpiderNaming.downloadDirname(for: info, preferJapanese: preferJapaneseTitle)
            try? database?.putDownloadDirname(gid: info.gid, dirname: name)
            dirname = name
        }
        return root.appendingPathComponent(dirname!, isDirectory: true)
    }
}

/// 单个画廊的图片存取（缓存目录 / 下载目录）。对应 Android `spider/SpiderDen.java`。
///
/// - 阅读模式：写入 `ImageDiskCache`（开启"阅读时同步下载"时写下载目录）；读取先缓存后下载目录（只读）
/// - 下载模式：写入下载目录；读取下载目录，没有时从缓存复制过来
public final class SpiderDen: @unchecked Sendable {
    public let galleryInfo: GalleryInfo
    public let location: DownloadLocation
    public let cache: ImageDiskCache?
    /// 下载临时文件目录
    public let tempDirectory: URL
    private let lock = NSLock()
    private var _mode: LoaderMode = .read
    private var _downloadDir: URL?
    /// 已确认没有既有下载目录（避免阅读时反复扫描下载根目录）
    private var _noExistingDir = false
    /// 该画廊下载项已被删除：禁止后续任何后台写盘重新建目录或写 `DOWNLOAD_DIRNAME`
    private var _invalidated = false
    private var _syncDownloadWhileReading: Bool
    private let fileManager = FileManager()

    public init(galleryInfo: GalleryInfo, location: DownloadLocation, cache: ImageDiskCache?,
                tempDirectory: URL? = nil, syncDownloadWhileReading: Bool = false) {
        self.galleryInfo = galleryInfo
        self.location = location
        self.cache = cache
        self.tempDirectory = tempDirectory
            ?? cache?.directory.appendingPathComponent(".tmp", isDirectory: true)
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("ehspider", isDirectory: true)
        _syncDownloadWhileReading = syncDownloadWhileReading
    }

    var gid: Int64 { galleryInfo.gid }

    public var mode: LoaderMode {
        get { lock.withLock { _mode } }
        set { lock.withLock { _mode = newValue; _noExistingDir = false } }
    }

    public var syncDownloadWhileReading: Bool {
        get { lock.withLock { _syncDownloadWhileReading } }
        set { lock.withLock { _syncDownloadWhileReading = newValue } }
    }

    public var isDownloadMode: Bool { mode == .download }

    /// 标记下载目录已失效（删除下载时同步调用，阻断未退出的 worker 或阅读器再次建目录/写盘）
    public func invalidateDownloadDir() {
        lock.withLock {
            _invalidated = true
            _downloadDir = nil
            _noExistingDir = true
        }
    }

    /// 重新允许写入下载目录（画廊仍在阅读器中打开、删除后又重新开始下载时调用）
    public func revalidateDownloadDir() {
        lock.withLock {
            _invalidated = false
            _downloadDir = nil
            _noExistingDir = false
        }
    }

    public var isDownloadDirInvalidated: Bool {
        lock.withLock { _invalidated }
    }

    /// 仅已存在于 `DOWNLOADS` 表的画廊允许“阅读时同步下载”写入下载目录，避免纯在线阅读产生孤儿目录与孤儿映射。
    private var isTrackedDownload: Bool {
        guard let db = location.database else { return false }
        return (try? db.containDownloadInfo(gid: gid)) ?? false
    }

    private var shouldSyncDownloadWhileReading: Bool {
        mode == .read && syncDownloadWhileReading && !isDownloadDirInvalidated && isTrackedDownload
    }

    // MARK: - 下载目录

    private func resolveDownloadDirLocked() -> URL? {
        if _invalidated { return nil }
        if let d = _downloadDir { return d }
        _downloadDir = location.galleryDownloadDir(for: galleryInfo)
        return _downloadDir
    }

    /// 对应 `prepareDownloadStorage`：下载模式下确保目录存在
    @discardableResult
    public func prepareDownloadStorage() -> Bool {
        if mode != .download { return true }
        if isDownloadDirInvalidated { return false }
        return ensureDownloadDirExists()
    }

    private func ensureDownloadDirExists() -> Bool {
        guard let dir = lock.withLock({ resolveDownloadDirLocked() }) else { return false }
        if ImageFiles.isDirectory(dir, fileManager: fileManager) { return true }
        do {
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
            return true
        } catch {
            return false
        }
    }

    /// 对应 `isReady`
    public var isReady: Bool {
        switch mode {
        case .read: return true
        case .download:
            let (invalidated, d) = lock.withLock { (_invalidated, _downloadDir) }
            guard !invalidated, let d else { return false }
            return ImageFiles.isDirectory(d, fileManager: fileManager)
        }
    }

    /// 已存在的下载目录（对应 `getDownloadDir`）
    public var downloadDir: URL? {
        // 未登记过目录名时不生成新名字，避免阅读时登记无用的 DOWNLOAD_DIRNAME
        let dir: URL? = lock.withLock {
            if _invalidated { return nil }
            if let d = _downloadDir { return d }
            if _noExistingDir { return nil }
            if let existing = location.existingGalleryDownloadDir(gid: gid) {
                _downloadDir = existing
                return existing
            }
            _noExistingDir = true
            return nil
        }
        guard let dir, ImageFiles.isDirectory(dir, fileManager: fileManager) else { return nil }
        return dir
    }

    // MARK: - 查询

    private func cacheKey(_ index: Int) -> String { EhCacheKeyFactory.getImageKey(gid, index) }

    private func containInCache(_ index: Int) -> Bool { cache?.contains(cacheKey(index)) ?? false }

    private func findInDownloadDir(_ index: Int) -> URL? {
        guard let dir = downloadDir else { return nil }
        return SpiderNaming.findImageFile(in: dir, index: index, fileManager: fileManager)
    }

    /// 对应 `copyFromCacheToDownloadDir`
    @discardableResult
    func copyFromCacheToDownloadDir(_ index: Int) -> URL? {
        guard let cache, let dir = downloadDir, let src = cache.get(cacheKey(index)),
              let ext = ImageFiles.sniffExtension(fileAt: src) else { return nil }
        let dst = dir.appendingPathComponent(SpiderNaming.imageFilename(index: index, extension: SpiderNaming.fixExtension(ext)))
        try? fileManager.removeItem(at: dst)
        do {
            try fileManager.copyItem(at: src, to: dst)
            return dst
        } catch {
            return nil
        }
    }

    /// 对应 `contain`
    public func contains(_ index: Int) -> Bool {
        switch mode {
        case .read: return containInCache(index) || findInDownloadDir(index) != nil
        case .download: return findInDownloadDir(index) != nil || copyFromCacheToDownloadDir(index) != nil
        }
    }

    /// 某页图片文件（对应 `openInputStreamPipe`）。读取优先级见类型说明
    public func fileURL(for index: Int) -> URL? {
        switch mode {
        case .read:
            if shouldSyncDownloadWhileReading {
                if let u = findInDownloadDir(index) ?? copyFromCacheToDownloadDir(index) { return u }
                return cache?.get(cacheKey(index))
            }
            // 下载目录中的完整图片优先（与"读取优先下载目录"一致）；阅读模式不触发缓存→下载目录复制
            return findInDownloadDir(index) ?? cache?.get(cacheKey(index))
        case .download:
            return findInDownloadDir(index) ?? copyFromCacheToDownloadDir(index)
        }
    }

    // MARK: - 写入

    /// 生成下载临时文件路径
    public func makeTempFileURL() -> URL {
        try? fileManager.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        return tempDirectory.appendingPathComponent("\(gid)-\(UUID().uuidString)")
    }

    private func commitToDownloadDir(_ index: Int, _ temp: URL, _ ext: String) throws -> URL {
        guard !isDownloadDirInvalidated else {
            throw EhError.cancelled
        }
        guard let dir = downloadDir ?? (ensureDownloadDirExists() ? lock.withLock({ _invalidated ? nil : _downloadDir }) : nil) else {
            throw EhError.other("写入失败：下载目录不可用")
        }
        guard !isDownloadDirInvalidated else {
            throw EhError.cancelled
        }
        let dst = dir.appendingPathComponent(SpiderNaming.imageFilename(index: index, extension: SpiderNaming.fixExtension(ext)))
        // 优先原子 rename；跨卷（EXDEV）时复制到目标目录临时文件再原子替换。替换成功后再清理旧扩展名。
        if rename(temp.path, dst.path) != 0 {
            guard errno == EXDEV else { throw CocoaError(.fileWriteUnknown) }
            let staging = dir.appendingPathComponent(".tmp-\(UUID().uuidString)")
            try fileManager.copyItem(at: temp, to: staging)
            guard rename(staging.path, dst.path) == 0 else {
                try? fileManager.removeItem(at: staging)
                throw CocoaError(.fileWriteUnknown)
            }
            try? fileManager.removeItem(at: temp)
        }
        for name in SpiderNaming.imageFilenameCandidates(index: index) where name != dst.lastPathComponent {
            try? fileManager.removeItem(at: dir.appendingPathComponent(name))
        }
        return dst
    }

    /// 把下载完成的临时文件放到最终位置（对应 `openOutputStreamPipe` + 写入）。返回最终文件 URL
    /// - Parameter ext: 带点扩展名
    public func commit(_ index: Int, tempFile: URL, extension ext: String) throws -> URL {
        switch mode {
        case .read:
            // 若该页原本已存在于下载目录（如在已下载画廊中执行“刷新本页”），须原子覆盖下载目录并清缓存，
            // 否则 fileURL(for:) 仍会优先返回下载目录中的旧图。
            if findInDownloadDir(index) != nil || (shouldSyncDownloadWhileReading && ensureDownloadDirExists()) {
                if let u = try? commitToDownloadDir(index, tempFile, ext) {
                    _ = cache?.remove(cacheKey(index))
                    return u
                }
            }
            guard let cache else { throw EhError.other("写入失败：缓存不可用") }
            return try cache.put(cacheKey(index), movingFileAt: tempFile)
        case .download:
            return try commitToDownloadDir(index, tempFile, ext)
        }
    }

    /// 对应 `remove`：删除缓存与下载目录中的该页
    @discardableResult
    public func remove(_ index: Int) -> Bool {
        var result = cache?.remove(cacheKey(index)) ?? false
        if let dir = downloadDir {
            for name in SpiderNaming.imageFilenameCandidates(index: index) {
                result = ((try? fileManager.removeItem(at: dir.appendingPathComponent(name))) != nil) || result
            }
        }
        return result
    }
}
