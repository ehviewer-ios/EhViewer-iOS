import Foundation

/// 阅读图片磁盘缓存（LRU，按总字节限额）。对应 Android `SpiderDen.sCache`（`SimpleDiskCache(cacheDir/image, readCacheSize MB)`）。
///
/// - 每个键一个文件，文件名为键的安全形式（`image:gid:index` → `image_gid_index`）
/// - 访问时更新修改时间作为 LRU 依据；写入后超出限额从最旧开始删除
/// - 多个 `GalleryLoader` 共享同一个实例（线程安全）
public final class ImageDiskCache: @unchecked Sendable {
    public let directory: URL
    private let lock = NSLock()
    private var maxBytes: Int64
    /// 文件名 → (大小, 最近访问时间)
    private var entries: [String: (size: Int64, access: Date)] = [:]
    private var totalBytes: Int64 = 0
    private let fileManager = FileManager()

    /// - Parameters:
    ///   - maxBytes: 对应 `clamp(readCacheSize, 40, 640) MB`
    ///   - deferScan: 为 true 时不立即扫盘（由调用方在后台线程调用 `scan()`，避免冷启动阻塞主线程）
    public init(directory: URL, maxBytes: Int64, deferScan: Bool = false) {
        self.directory = directory
        self.maxBytes = max(maxBytes, 1)
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        if !deferScan { scan() }
    }

    /// 以设置中的 MB 数构造（clamp 到 40...640）
    public convenience init(directory: URL, readCacheSizeMB: Int, deferScan: Bool = false) {
        self.init(directory: directory, maxBytes: Self.bytes(forMB: readCacheSizeMB), deferScan: deferScan)
    }

    public static func bytes(forMB mb: Int) -> Int64 {
        Int64(min(max(mb, 40), 640)) * 1024 * 1024
    }

    public var size: Int64 { lock.withLock { totalBytes } }
    public var limit: Int64 {
        get { lock.withLock { maxBytes } }
        set {
            lock.withLock { maxBytes = max(newValue, 1) }
            trim()
        }
    }

    static func filename(forKey key: String) -> String {
        var s = ""
        for ch in key.unicodeScalars {
            if CharacterSet.alphanumerics.contains(ch) || ch == "-" || ch == "_" || ch == "." {
                s.unicodeScalars.append(ch)
            } else {
                s += "_"
            }
        }
        return s
    }

    public func fileURL(forKey key: String) -> URL {
        directory.appendingPathComponent(Self.filename(forKey: key))
    }

    public func contains(_ key: String) -> Bool {
        fileManager.fileExists(atPath: fileURL(forKey: key).path)
    }

    /// 读取：存在则返回文件 URL 并更新 LRU
    public func get(_ key: String) -> URL? {
        let name = Self.filename(forKey: key)
        let url = directory.appendingPathComponent(name)
        let now = Date()
        let exists: Bool = lock.withLock {
            guard fileManager.fileExists(atPath: url.path) else {
                if let e = entries.removeValue(forKey: name) { totalBytes -= e.size }
                return false
            }
            if entries[name] == nil {
                let sz = ImageFiles.fileSize(url, fileManager: fileManager)
                entries[name] = (sz, now)
                totalBytes += sz
            } else {
                entries[name]?.access = now
            }
            return true
        }
        guard exists else { return nil }
        try? fileManager.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
        return url
    }

    /// 把临时文件移入缓存（覆盖已有）。返回缓存中的文件 URL
    @discardableResult
    public func put(_ key: String, movingFileAt source: URL) throws -> URL {
        let name = Self.filename(forKey: key)
        let dst = directory.appendingPathComponent(name)
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try lock.withLock {
            if fileManager.fileExists(atPath: dst.path) { try? fileManager.removeItem(at: dst) }
            try fileManager.moveItem(at: source, to: dst)
            let sz = ImageFiles.fileSize(dst, fileManager: fileManager)
            if let old = entries[name] { totalBytes -= old.size }
            entries[name] = (sz, Date())
            totalBytes += sz
        }
        trim(keeping: name)
        return dst
    }

    @discardableResult
    public func remove(_ key: String) -> Bool {
        let name = Self.filename(forKey: key)
        let url = directory.appendingPathComponent(name)
        return lock.withLock {
            if let e = entries.removeValue(forKey: name) { totalBytes -= e.size }
            return (try? fileManager.removeItem(at: url)) != nil
        }
    }

    public func clear() {
        lock.withLock {
            let names = (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? Array(entries.keys)
            entries.removeAll()
            totalBytes = 0
            for n in names { try? fileManager.removeItem(at: directory.appendingPathComponent(n)) }
        }
    }

    /// 扫描缓存目录重建索引并裁剪超额文件（可在后台线程调用）
    public func scan() {
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return }
        var map: [String: (Int64, Date)] = [:]
        var total: Int64 = 0
        for n in names {
            let url = directory.appendingPathComponent(n)
            guard let attrs = try? fileManager.attributesOfItem(atPath: url.path),
                  (attrs[.type] as? FileAttributeType) != .typeDirectory else { continue }
            let sz = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let date = attrs[.modificationDate] as? Date ?? .distantPast
            map[n] = (sz, date)
            total += sz
        }
        lock.withLock {
            // 保留扫盘期间并发 put 写入的新项
            for (k, v) in entries where map[k] == nil {
                map[k] = (v.size, v.access)
                total += v.size
            }
            entries = map.mapValues { (size: $0.0, access: $0.1) }
            totalBytes = total
        }
        trim()
    }

    /// 超限时按访问时间从旧到新删除（不删除 keeping）
    private func trim(keeping: String? = nil) {
        lock.withLock {
            guard totalBytes > maxBytes else { return }
            for (name, e) in entries.sorted(by: { $0.value.access < $1.value.access }) {
                if totalBytes <= maxBytes { break }
                if name == keeping { continue }
                entries.removeValue(forKey: name)
                totalBytes -= e.size
                try? fileManager.removeItem(at: directory.appendingPathComponent(name))
            }
        }
    }
}

/// `.ehviewer` 缓存（Caches/spider_info/{gid}）。对应 Android `EhApplication.getSpiderInfoCache`
public struct SpiderInfoCache: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public func fileURL(gid: Int64) -> URL { directory.appendingPathComponent(String(gid)) }

    public func read(gid: Int64) -> SpiderInfo? {
        SpiderInfo.read(contentsOf: fileURL(gid: gid))
    }

    public func write(_ info: SpiderInfo) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? info.write(to: fileURL(gid: info.gid))
    }

    public func remove(gid: Int64) {
        try? FileManager.default.removeItem(at: fileURL(gid: gid))
    }
}
