import Foundation

/// 按 gid 共享 `GalleryLoader` 并引用计数。对应 `SpiderQueen.obtainSpiderQueen / releaseSpiderQueen`（sQueenMap）。
///
/// - 阅读器：`obtain(info, mode: .read)`，关闭时 `loader.close()` 或 `release(loader, mode: .read)`
/// - 下载：`obtainWithEvents(info, mode: .download)`（先订阅事件再切换模式，避免漏掉事件），结束时 `release(loader, mode: .download)`
/// - 读、下载引用都归零时停止并移除
public actor GalleryLoaderRegistry {
    private struct Entry {
        let loader: GalleryLoader
        var read = 0
        var download = 0

        var isEmpty: Bool { read == 0 && download == 0 }
    }

    private var entries: [Int64: Entry] = [:]
    public private(set) var environment: SpiderEnvironment
    /// 自定义构造（测试用）
    private let factory: (@Sendable (GalleryInfo, SpiderEnvironment, GalleryLoaderRegistry) -> GalleryLoader)?

    public init(environment: SpiderEnvironment) {
        self.environment = environment
        factory = nil
    }

    init(environment: SpiderEnvironment,
         factory: @escaping @Sendable (GalleryInfo, SpiderEnvironment, GalleryLoaderRegistry) -> GalleryLoader) {
        self.environment = environment
        self.factory = factory
    }

    /// 更新设置 / 依赖。只影响之后新建的加载器（与 Android 每次新建 SpiderQueen 时读设置一致）
    public func updateEnvironment(_ transform: @Sendable (inout SpiderEnvironment) -> Void) {
        transform(&environment)
    }

    /// 在 actor 隔离内同步完成登记与引用计数递增，避免跨 await 重入导致返回已被 stop 的加载器
    private func obtainEntry(_ info: GalleryInfo, mode: LoaderMode) -> (GalleryLoader, isNew: Bool) {
        var entry: Entry
        let isNew: Bool
        if let existing = entries[info.gid] {
            entry = existing
            isNew = false
        } else {
            let l = factory?(info, environment, self) ?? GalleryLoader(galleryInfo: info, environment: environment, registry: self)
            entry = Entry(loader: l)
            isNew = true
        }
        switch mode {
        case .read: entry.read += 1
        case .download: entry.download = min(entry.download + 1, 1)
        }
        entries[info.gid] = entry
        return (entry.loader, isNew)
    }

    /// 获取（必要时创建并启动）加载器，并增加 mode 引用
    public func obtain(_ info: GalleryInfo, mode: LoaderMode) async -> GalleryLoader {
        let (loader, isNew) = obtainEntry(info, mode: mode)
        await loader.retain(mode)
        if isNew { await loader.start() }
        return loader
    }

    /// 同 `obtain`，但在切换模式之前订阅事件
    public func obtainWithEvents(_ info: GalleryInfo, mode: LoaderMode) async -> (GalleryLoader, AsyncStream<LoaderEvent>) {
        await obtainWithEvents(info, mode: mode, download: nil)
    }

    func obtainWithEvents(_ info: GalleryInfo, mode: LoaderMode,
                          download: GalleryLoader.DownloadContext?) async -> (GalleryLoader, AsyncStream<LoaderEvent>) {
        let (loader, isNew) = obtainEntry(info, mode: mode)
        let stream = loader.events
        await loader.retain(mode, download: download)
        if isNew { await loader.start() }
        return (loader, stream)
    }

    /// 释放 mode 引用；无引用时同步移出表并停止
    public func release(_ loader: GalleryLoader, mode: LoaderMode, waitForStop: Bool = false) async {
        guard var entry = entries[loader.gid], entry.loader === loader else {
            // 已被移除（重复释放）
            if waitForStop { await loader.stopAndWait() }
            return
        }
        switch mode {
        case .read: entry.read = max(entry.read - 1, 0)
        case .download: entry.download = max(entry.download - 1, 0)
        }
        let shouldStop = entry.isEmpty
        if shouldStop {
            entries.removeValue(forKey: loader.gid)
        } else {
            entries[loader.gid] = entry
        }
        _ = await loader.release(mode)
        if shouldStop {
            if waitForStop {
                await loader.stopAndWait()
            } else {
                await loader.stop()
            }
        }
    }

    /// 标记指定 gid 正在运行的加载器停止写入下载目录（即使用户仍在阅读器中打开也不再触碰 download/）
    public func invalidateDownload(gid: Int64) async {
        await entries[gid]?.loader.invalidateDownloadStorage()
    }

    public func loader(gid: Int64) -> GalleryLoader? { entries[gid]?.loader }

    public var activeCount: Int { entries.count }

    /// 对应 `SpiderQueen.resetReadingProgress`
    public func resetReadingProgress(gid: Int64) async {
        await entries[gid]?.loader.resetReadingProgress()
    }
}
