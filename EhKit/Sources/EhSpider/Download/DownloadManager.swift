import EhStorage
import Foundation
import Observation

/// 下载事件（供 App 层发通知）。对应 Android `DownloadManager.DownloadListener`
public enum DownloadEvent: Sendable, Hashable {
    case started(DownloadInfo)
    /// 速度 / 剩余时间更新（每 2 秒）
    case progress(DownloadInfo)
    /// 有页面完成
    case pageFinished(DownloadInfo)
    /// 画廊下载结束（state 为 FINISH 或 FAILED）
    case finished(DownloadInfo)
    case cancelled(DownloadInfo)
    case got509
}

/// 下载管理。对应 Android `download/DownloadManager.java`（+ `DownloadService` 的动作分发）。
///
/// - 状态数值与 `DownloadInfo.state*` 一致（NONE=0 / WAIT=1 / DOWNLOAD=2 / FINISH=3 / FAILED=4），直接持久化到 `EhDatabase`
/// - 同一时间只下载一个画廊（与 Android 一致），其余在等待队列
/// - 每个画廊通过 `GalleryLoaderRegistry` 以下载模式获取 `GalleryLoader`（可与阅读器共享）
/// - iOS 后台：App 层在进入后台 / 后台时间将尽 / 回到前台时调用 `enterBackground()` / `backgroundTimeWillExpire()` / `enterForeground()`
@MainActor
@Observable
public final class DownloadManager {
    public nonisolated static let defaultArchiverLabel = "档案"

    @ObservationIgnored public let database: EhDatabase
    @ObservationIgnored public let registry: GalleryLoaderRegistry
    @ObservationIgnored public var location: DownloadLocation
    @ObservationIgnored public var spiderInfoCache: SpiderInfoCache?
    /// 对应 `Settings.getDownloadOrder()`：true 时批量开始按列表顺序入队
    @ObservationIgnored public var downloadOrderAsc: Bool
    /// 速度统计周期（Android 为 2 秒）
    @ObservationIgnored public var speedInterval: Duration = .seconds(2)
    @ObservationIgnored let now: @Sendable () -> Int64

    // MARK: 可观察状态

    /// gid → 下载项
    public private(set) var infos: [Int64: DownloadInfo] = [:]
    /// gid → 下载状态（仅增删或 state 变化时更新；页进度与速度刷新不触发，避免浏览/收藏/历史页整表重绘）
    public private(set) var states: [Int64: Int] = [:]
    /// 是否存在可开始的下载项（仅随 states / 增删更新）
    public private(set) var hasStartableDownloads = false
    /// 全部下载项的顺序（对应 mAllInfoList，默认 TIME 降序）
    public private(set) var order: [Int64] = [] {
        didSet { listRevision &+= 1 }
    }
    /// 影响列表筛选和排序的修改。速度、进度变化不使搜索缓存失效。
    public private(set) var listRevision = 0
    /// 标签（TIME 升序）。不含默认标签（nil）
    public private(set) var labelList: [DownloadLabel] = []
    /// 等待队列（gid）
    public private(set) var waitList: [Int64] = []
    /// 当前下载的 gid
    public private(set) var currentGid: Int64?
    /// 因后台时间耗尽而暂停（回到前台后自动继续）
    public private(set) var isSuspended = false
    public private(set) var isInBackground = false
    var activeImports = 0
    public var isImporting: Bool { activeImports > 0 }

    // MARK: 内部

    /// 无 Observation 订阅的快照（供 `structuralInfo` 与 `labelCount` 配合 `listRevision` 读取）
    @ObservationIgnored private var _infosSnapshot: [Int64: DownloadInfo] = [:]
    /// 线程安全的已下载 gid 集合（供后台封面加载 O(1) 跳过未下载画廊的 SQLite 查询）
    @ObservationIgnored private let knownGids = LockedBox<Set<Int64>>([])
    /// 已请求删除的 gid 集合（同步阻断排队中尚未执行的 obtain 再次拉起下载并建目录）
    @ObservationIgnored private let deletedGids = LockedBox<Set<Int64>>([])

    /// 当前任务获取加载器的 Task（释放时等待它完成后再 release，保证与后续 obtain 的顺序）
    @ObservationIgnored private var currentObtain: Task<(GalleryLoader, AsyncStream<LoaderEvent>)?, Never>?
    /// 当前活跃下载任务对应的加载器（删除时用于同步阻断 SpiderDen 写盘）
    @ObservationIgnored private var currentLoader: GalleryLoader?
    @ObservationIgnored private var currentGeneration: UUID?
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var registryChain: Task<Void, Never>?
    @ObservationIgnored private var speedTask: Task<Void, Never>?
    @ObservationIgnored private let speed = SpeedReminder()
    /// 每本至多让位一次。仅在本轮队列内保留换节点参数和重试次数，不写入磁盘。
    @ObservationIgnored private var yieldedPages: [Int64: GalleryLoader.DeferredPage] = [:]

    /// 已接收但尚未校验入库的图片按各自的字节比例折算成页数。
    public var partialPageProgress: Double { speed.partialPageProgress }
    public var receivedBytes: Int64 { speed.receivedBytes }
    @ObservationIgnored private let broadcaster = EventBroadcaster<DownloadEvent>()

    /// - Parameters:
    ///   - restorePending: 为 true 时把数据库中处于 WAIT / DOWNLOAD 的项重新排队（用于 App 被系统终止后恢复）。
    ///     传 false 时按 Android 的规则将等待与下载状态重置为 NONE
    public init(database: EhDatabase, registry: GalleryLoaderRegistry, location: DownloadLocation,
                spiderInfoCache: SpiderInfoCache? = nil, downloadOrderAsc: Bool = true, restorePending: Bool = true,
                now: @escaping @Sendable () -> Int64 = EhDatabase.currentTimeMillis) {
        self.database = database
        self.registry = registry
        self.location = location
        self.spiderInfoCache = spiderInfoCache
        self.downloadOrderAsc = downloadOrderAsc
        self.now = now
        reloadFromDatabase(restorePending: restorePending)
    }

    /// 从数据库重新加载（保留正在进行与排队的下载运行时状态，避免运行期刷新清空队列）
    public func reloadFromDatabase(restorePending: Bool = false) {
        var labels = (try? database.allDownloadLabels()) ?? []
        guard let all = try? database.allDownloadInfo(preservingPending: restorePending) else { return }
        let activeGid = currentGid
        let existingInfos = infos
        let existingWait = waitList
        let waiting = Set(existingWait)
        var knownLabels = Set(labels.compactMap(\.label))
        var map: [Int64: DownloadInfo] = [:]
        var ids: [Int64] = []
        var pending: [Int64] = []
        for var info in all {
            if let label = info.label, knownLabels.insert(label).inserted {
                if let added = try? database.addDownloadLabel(label) { labels.append(added) }
            }
            if (info.gid == activeGid || waiting.contains(info.gid)), let running = existingInfos[info.gid] {
                info.state = info.gid == activeGid ? running.state : DownloadInfo.stateWait
                info.finished = running.finished
                info.downloaded = running.downloaded
                info.total = running.total
                info.legacy = running.legacy
                info.speed = running.speed
                info.remaining = running.remaining
            } else if restorePending, info.state == DownloadInfo.stateWait || info.state == DownloadInfo.stateDownload {
                info.state = DownloadInfo.stateWait
                pending.append(info.gid)
            }
            if map[info.gid] == nil { ids.append(info.gid) }
            map[info.gid] = info
        }
        if restorePending, !pending.isEmpty, let url = suspendedQueueURL,
           let data = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode([Int64].self, from: data) {
            // 快照仅用于还原顺序。以数据库为准，手动停止和已完成的任务不会重新入队。
            var remaining = Set(pending)
            let ordered = saved.filter { remaining.remove($0) != nil }
            pending = ordered + pending.filter { remaining.contains($0) }
            try? FileManager.default.removeItem(at: url)
        }
        var mergedWait = existingWait.filter { $0 != activeGid && map[$0] != nil }
        for gid in pending where gid != activeGid && !waiting.contains(gid) {
            mergedWait.append(gid)
        }
        labelList = labels
        deletedGids.withLock { $0.subtract(map.keys) }
        replaceAllInfos(map)
        order = ids
        waitList = mergedWait
        if !mergedWait.isEmpty { ensureDownload() }
    }

    /// 订阅下载事件（每次访问一个新订阅）
    public nonisolated var events: AsyncStream<DownloadEvent> { broadcaster.subscribe() }

    // MARK: - 查询

    /// 全部下载项（顺序同 Android mAllInfoList）
    public var allInfoList: [DownloadInfo] { order.compactMap { infos[$0] } }

    /// 某标签的下载项；nil 为默认标签（对应 getDefaultDownloadInfoList / getLabelDownloadInfoList）
    public func downloadInfoList(label: String?) -> [DownloadInfo] {
        order.compactMap { infos[$0] }.filter { $0.label == label }
    }

    public func labelCount(_ label: String?) -> Int {
        _ = listRevision
        return _infosSnapshot.values.reduce(0) { $0 + ($1.label == label ? 1 : 0) }
    }

    public func containLabel(_ label: String?) -> Bool {
        guard let label else { return false }
        return labelList.contains { $0.label == label }
    }

    public func containDownloadInfo(_ gid: Int64) -> Bool { states[gid] != nil }
    public func downloadInfo(_ gid: Int64) -> DownloadInfo? { infos[gid] }

    /// 仅订阅 `listRevision` 的下载项快照（不订阅页进度与速度刷新，供下载列表非活跃行与筛选使用）
    public func structuralInfo(_ gid: Int64) -> DownloadInfo? {
        _ = listRevision
        return _infosSnapshot[gid]
    }

    /// 对应 `getDownloadState`：不存在时为 INVALID（仅订阅 `states`，不受页进度与速度刷新影响）
    public func downloadState(_ gid: Int64) -> Int { states[gid] ?? DownloadInfo.stateInvalid }

    /// 线程安全的 O(1) 存在性查询（供后台封面加载跳过未下载画廊的 SQLite 查询）
    public nonisolated func hasDownloadedGallery(_ gid: Int64) -> Bool {
        knownGids.withLock { $0.contains(gid) }
    }

    /// 对应 `isIdle`
    public var isIdle: Bool { currentGid == nil && waitList.isEmpty }

    /// 有下载在进行或排队（App 据此决定是否申请后台时间）
    public var hasActiveDownloads: Bool { !isIdle }

    /// 已存在的下载目录（不创建）
    public func downloadDirectory(for gid: Int64) -> URL? {
        guard let dir = location.existingGalleryDownloadDir(gid: gid), ImageFiles.isDirectory(dir) else { return nil }
        return dir
    }

    // MARK: - 内部工具

    private static func isStartable(_ info: DownloadInfo) -> Bool {
        !isLocalOnly(info) && (info.state == DownloadInfo.stateNone || info.state == DownloadInfo.stateFailed)
    }

    private func recomputeHasStartable() {
        let next = _infosSnapshot.values.contains(where: Self.isStartable)
        if hasStartableDownloads != next { hasStartableDownloads = next }
    }

    private func storeInfo(_ info: DownloadInfo) {
        let gid = info.gid
        let previous = _infosSnapshot[gid]
        infos[gid] = info
        _infosSnapshot[gid] = info
        if previous == nil {
            knownGids.withLock { _ = $0.insert(gid) }
        }
        if states[gid] != info.state {
            states[gid] = info.state
            recomputeHasStartable()
        } else if previous.map(Self.isStartable) != Self.isStartable(info) {
            recomputeHasStartable()
        }
    }

    private func removeInfo(_ gid: Int64) {
        let hadStartable = _infosSnapshot[gid].map(Self.isStartable) ?? false
        infos.removeValue(forKey: gid)
        _infosSnapshot.removeValue(forKey: gid)
        knownGids.withLock { _ = $0.remove(gid) }
        if states.removeValue(forKey: gid) != nil, hadStartable {
            recomputeHasStartable()
        }
    }

    private func replaceAllInfos(_ map: [Int64: DownloadInfo]) {
        infos = map
        _infosSnapshot = map
        knownGids.withLock { $0 = Set(map.keys) }
        var nextStates: [Int64: Int] = [:]
        nextStates.reserveCapacity(map.count)
        for (gid, info) in map { nextStates[gid] = info.state }
        if states != nextStates { states = nextStates }
        recomputeHasStartable()
    }

    private func persist(_ gid: Int64) {
        guard let info = infos[gid] else { return }
        try? database.putDownloadInfo(info)
    }

    private func update(_ gid: Int64, persist shouldPersist: Bool = false, _ body: (inout DownloadInfo) -> Void) {
        guard var info = infos[gid] else { return }
        let previous = info
        body(&info)
        if previous.state != info.state || previous.label != info.label || previous.title != info.title
            || previous.titleJpn != info.titleJpn || previous.uploader != info.uploader
            || previous.rating != info.rating || previous.category != info.category || previous.time != info.time {
            listRevision &+= 1
        }
        storeInfo(info)
        if shouldPersist { try? database.putDownloadInfo(info) }
    }

    private func sortOrderByTimeDesc() {
        // 稳定排序：TIME 降序
        let indexed = order.enumerated().map { ($0.offset, $0.element) }
        order = indexed.sorted { a, b in
            let ta = infos[a.1]?.time ?? 0, tb = infos[b.1]?.time ?? 0
            return ta != tb ? ta > tb : a.0 < b.0
        }.map(\.1)
    }

    private func ensureLabelExists(_ label: String?) {
        guard let label, !containLabel(label) else { return }
        if let raw = try? database.addDownloadLabel(label) { labelList.append(raw) }
    }

    /// 串行执行注册表操作，保证 obtain / release 的先后顺序
    private func enqueueRegistryOp(_ op: @escaping @Sendable () async -> Void) {
        let previous = registryChain
        registryChain = Task.detached(priority: .medium) {
            await previous?.value
            await op()
        }
    }

    // MARK: - 调度（对应 ensureDownload）

    private func ensureDownload() {
        guard currentGid == nil, !isSuspended else { return }
        while !waitList.isEmpty {
            let gid = waitList.removeFirst()
            guard infos[gid] != nil else { continue }
            startCurrent(gid)
            return
        }
    }

    private func startCurrent(_ gid: Int64) {
        update(gid, persist: true) { info in
            info.state = DownloadInfo.stateDownload
            info.speed = -1
            info.remaining = -1
            // 沿用入队时已知的页数，加载器发出 pageCount 时再校正。
            if info.total <= 0 { info.total = -1 }
            info.finished = 0
            info.downloaded = 0
            info.legacy = -1
        }
        guard let info = infos[gid] else { return }
        currentGid = gid
        let generation = UUID()
        currentGeneration = generation
        startSpeedReminder(generation: generation)
        broadcaster.yield(.started(info))

        let galleryInfo = info.galleryInfo
        let registry = registry
        let download = GalleryLoader.DownloadContext(resume: yieldedPages[gid]) { [weak self] page in
            guard let self, self.currentGeneration == generation, !self.waitList.isEmpty,
                  !self.isSuspended, self.yieldedPages[gid] == nil else { return false }
            self.yieldedPages[gid] = page
            self.stopCurrentDownloadInternal(newState: DownloadInfo.stateWait)
            self.waitList.append(gid)
            if self.isInBackground { self.saveBackgroundQueue() }
            self.ensureDownload()
            return true
        }
        // obtain 也走串行链；await Task.value 不受取消影响，保证拿到的加载器一定会被释放。
        // 下载任务固定使用 .medium：低于 UI（.userInteractive）与封面/阅读（.userInitiated），同时避免 .utility 在高并发下被饿死。
        let previous = registryChain
        let deleted = deletedGids
        let obtainTask = Task.detached(priority: .medium) { () -> (GalleryLoader, AsyncStream<LoaderEvent>)? in
            await previous?.value
            if deleted.withLock({ $0.contains(gid) }) { return nil }
            let pair = await registry.obtainWithEvents(galleryInfo, mode: .download, download: download)
            if deleted.withLock({ $0.contains(gid) }) {
                pair.0.den.invalidateDownloadDir()
                await registry.release(pair.0, mode: .download, waitForStop: true)
                return nil
            }
            return pair
        }
        registryChain = Task.detached(priority: .medium) { _ = await obtainTask.value }
        currentObtain = obtainTask
        let speed = self.speed
        eventTask = Task.detached(priority: .medium) { [weak self] in
            guard let (loader, events) = await obtainTask.value else { return }
            let stillActive = await MainActor.run { [weak self] () -> Bool in
                guard let self, self.currentGeneration == generation, self.currentGid == gid else { return false }
                self.currentLoader = loader
                return true
            }
            guard stillActive, !Task.isCancelled else { return }
            for await event in events {
                guard !Task.isCancelled else { break }
                // 高频字节进度完全在后台线程累加速率，不唤醒主线程
                if case let .pageProgress(index, received, total) = event {
                    speed.onDownload(generation: generation, index: index, contentLength: total ?? -1, receivedSize: received)
                    continue
                }
                let shouldContinue = await MainActor.run { [weak self] () -> Bool in
                    guard let self, self.currentGeneration == generation else { return false }
                    self.handle(event, gid: gid)
                    return true
                }
                if !shouldContinue { break }
            }
            // 若事件流在未发 .finished 的情况下提前结束，兜底清理并推进队列，避免死锁
            await MainActor.run { [weak self] in
                guard let self, self.currentGeneration == generation, self.currentGid == gid else { return }
                self.yieldedPages[gid] = nil
                self.stopSpeedReminder()
                self.releaseCurrentLoader()
                self.currentGid = nil
                if self.infos[gid]?.state == DownloadInfo.stateDownload {
                    self.update(gid, persist: true) {
                        $0.state = DownloadInfo.stateFailed
                        $0.speed = -1
                        $0.remaining = -1
                    }
                    if let info = self.infos[gid] { self.broadcaster.yield(.finished(info)) }
                }
                self.ensureDownload()
            }
        }
    }

    /// 释放当前任务的加载器（release 排在串行链上，位于之后任何 obtain 之前）
    private func releaseCurrentLoader(waitForStop: Bool = false) {
        currentGeneration = nil
        eventTask?.cancel()
        eventTask = nil
        if waitForStop {
            currentLoader?.den.invalidateDownloadDir()
        }
        currentLoader = nil
        if let obtain = currentObtain {
            let registry = registry
            enqueueRegistryOp {
                guard let (loader, _) = await obtain.value else { return }
                if waitForStop { loader.den.invalidateDownloadDir() }
                await registry.release(loader, mode: .download, waitForStop: waitForStop)
            }
        }
        currentObtain = nil
    }

    /// 等待串行链中排队的加载器释放与删除后清理全部完成
    public func waitForPendingCleanup() async {
        await registryChain?.value
    }

    private func handle(_ event: LoaderEvent, gid: Int64) {
        switch event {
        case let .pageCount(pages):
            update(gid) { $0.total = pages }
        case let .pageProgress(index, received, total):
            speed.onDownload(index: index, contentLength: total ?? -1, receivedSize: received)
        case let .pageLoaded(index, _, progress):
            speed.onDone(index: index)
            update(gid) {
                $0.finished = progress.finished
                $0.downloaded = progress.downloaded
                $0.total = progress.total
            }
            if let info = infos[gid] { broadcaster.yield(.pageFinished(info)) }
        case let .pageFailed(index, _, progress):
            speed.onDone(index: index)
            update(gid) {
                $0.finished = progress.finished
                $0.downloaded = progress.downloaded
                $0.total = progress.total
            }
        case .got509:
            broadcaster.yield(.got509)
        case let .finished(progress, downloadMode):
            guard downloadMode else { return }
            finishCurrent(gid, progress: progress)
        case .error:
            break
        }
    }

    /// 对应 NotifyTask TYPE_ON_FINISH
    private func finishCurrent(_ gid: Int64, progress: LoaderProgress) {
        guard currentGid == gid else { return }
        yieldedPages[gid] = nil
        speed.onFinish()
        releaseCurrentLoader()
        currentGid = nil
        stopSpeedReminder()
        update(gid, persist: true) { info in
            info.finished = progress.finished
            info.downloaded = progress.downloaded
            info.total = progress.total
            info.legacy = progress.total - progress.finished
            info.state = info.legacy == 0 ? DownloadInfo.stateFinish : DownloadInfo.stateFailed
        }
        if let info = infos[gid] { broadcaster.yield(.finished(info)) }
        ensureDownload()
        if isInBackground && isIdle { clearBackgroundQueue() }
    }

    // MARK: - 开始

    /// 是否为仅本地来源（压缩包或本地相册），不可发往 E-Hentai 下载队列
    public nonisolated static func isLocalOnly(_ info: DownloadInfo) -> Bool {
        info.archiveUri != nil || info.token == Self.localToken
    }

    /// 对应 `startDownload(GalleryInfo, label)`
    public func startDownload(_ galleryInfo: GalleryInfo, label: String?) {
        if currentGid == galleryInfo.gid || galleryInfo.token == Self.localToken { return }
        deletedGids.withLock { _ = $0.remove(galleryInfo.gid) }
        let pages = (1...SpiderInfo.maxPages).contains(galleryInfo.pages) ? galleryInfo.pages : 0
        if let info = infos[galleryInfo.gid] {
            if Self.isLocalOnly(info) { return }
            _ = repairMetadataIfNeeded(from: galleryInfo)
            if info.state != DownloadInfo.stateWait {
                update(info.gid, persist: true) {
                    $0.state = DownloadInfo.stateWait
                    if $0.total <= 0 { $0.total = pages }
                }
                waitList.append(info.gid)
                ensureDownload()
            }
            return
        }
        // 与 Android 不同：标签不存在时自动创建（Android 静默放弃）
        ensureLabelExists(label)
        var info = DownloadInfo(galleryInfo, state: DownloadInfo.stateWait, time: now(), label: label)
        info.total = pages
        storeInfo(info)
        order.insert(info.gid, at: 0)
        waitList.append(info.gid)
        try? database.putDownloadInfo(info)
        ensureDownload()
        try? database.putHistoryInfo(galleryInfo)
    }

    /// 对应 `startRangeDownload`：NONE / FAILED / FINISH 的项入队
    public func startRangeDownload(_ gids: [Int64]) {
        deletedGids.withLock { $0.subtract(gids) }
        var changed = false
        let seq: [Int64] = downloadOrderAsc ? gids : gids.reversed()
        for gid in seq {
            guard let info = infos[gid], !Self.isLocalOnly(info) else { continue }
            if info.state == DownloadInfo.stateNone || info.state == DownloadInfo.stateFailed
                || info.state == DownloadInfo.stateFinish {
                changed = true
                update(gid, persist: true) { $0.state = DownloadInfo.stateWait }
                waitList.append(gid)
            }
        }
        if changed { ensureDownload() }
    }

    /// 对应 `startAllDownload`：NONE / FAILED 的项入队
    public func startAllDownload() {
        deletedGids.withLock { $0.subtract(order) }
        var changed = false
        for gid in order {
            guard let info = infos[gid], !Self.isLocalOnly(info) else { continue }
            if info.state == DownloadInfo.stateNone || info.state == DownloadInfo.stateFailed {
                changed = true
                update(gid, persist: true) { $0.state = DownloadInfo.stateWait }
                if downloadOrderAsc { waitList.append(gid) } else { waitList.insert(gid, at: 0) }
            }
        }
        if changed { ensureDownload() }
    }

    // MARK: - 添加（不下载）

    /// 对应 `addDownload(List<DownloadInfo>)`（导入 / 数据迁移）
    public func addDownload(_ list: [DownloadInfo]) {
        deletedGids.withLock { $0.subtract(list.map(\.gid)) }
        for var info in list where infos[info.gid] == nil {
            if info.state == DownloadInfo.stateWait || info.state == DownloadInfo.stateDownload {
                info.state = DownloadInfo.stateNone
            }
            ensureLabelExists(info.label)
            storeInfo(info)
            order.append(info.gid)
            try? database.putDownloadInfo(info)
        }
        sortOrderByTimeDesc()
    }

    /// 对应 `addDownloadLabel(List<DownloadLabel>)`
    public func addDownloadLabels(_ labels: [DownloadLabel]) {
        for raw in labels {
            guard let l = raw.label, !containLabel(l) else { continue }
            if let added = try? database.addDownloadLabel(raw) { labelList.append(added) }
        }
    }

    /// 对应 `addDownload(GalleryInfo, label, state)`
    public func addDownload(_ galleryInfo: GalleryInfo, label: String?, state: Int = DownloadInfo.stateNone) {
        guard infos[galleryInfo.gid] == nil else { return }
        deletedGids.withLock { _ = $0.remove(galleryInfo.gid) }
        ensureLabelExists(label)
        var info = DownloadInfo(galleryInfo, state: state, time: now(), label: label)
        if state == DownloadInfo.stateWait || state == DownloadInfo.stateDownload { info.state = DownloadInfo.stateNone }
        storeInfo(info)
        order.insert(info.gid, at: 0)
        try? database.putDownloadInfo(info)
    }

    func applyDirectoryCheck(_ info: DownloadInfo, dirname: String?) throws {
        if let dirname {
            try database.saveDownload(info, dirname: dirname)
        } else if infos[info.gid]?.state != info.state || infos[info.gid]?.legacy != info.legacy
                    || infos[info.gid]?.archiveUri != info.archiveUri {
            try database.putDownloadInfo(info)
        }
        storeInfo(info)
        listRevision &+= 1
    }

    /// 仅在确认目录内容后登记。补齐仅有数据库记录的画廊时保留已有标题、标签与排序。
    @discardableResult
    public func registerDirectory(_ incoming: DownloadInfo, dirname: String) throws -> DownloadInfo {
        deletedGids.withLock { _ = $0.remove(incoming.gid) }
        var info = incoming
        if let old = infos[info.gid] {
            guard old.archiveUri == nil, old.token == info.token, currentGid != info.gid,
                  !waitList.contains(info.gid) else { throw SpiderImportError.alreadyImported }
            info.time = old.time
            info.label = old.label ?? info.label
            info.title = old.title ?? info.title
            info.titleJpn = old.titleJpn ?? info.titleJpn
            info.thumb = old.thumb ?? info.thumb
            info.uploader = old.uploader ?? info.uploader
            info.posted = old.posted ?? info.posted
            info.simpleLanguage = old.simpleLanguage ?? info.simpleLanguage
            if old.category != EhCategory.unknown.rawValue { info.category = old.category }
            if old.rating > 0 { info.rating = old.rating }
        }
        try database.saveDownload(info, dirname: dirname)
        ensureLabelExists(info.label)
        if infos[info.gid] == nil { order.append(info.gid) }
        storeInfo(info)
        sortOrderByTimeDesc()
        return info
    }

    /// 标记为已完成（归档导入等）
    func markFinished(_ gid: Int64, pages: Int) {
        waitList.removeAll { $0 == gid }
        update(gid, persist: true) {
            $0.state = DownloadInfo.stateFinish
            $0.legacy = 0
            $0.total = pages
            $0.finished = pages
            $0.downloaded = pages
        }
    }

    /// 更新已存在下载项的元数据（标题、封面等），保留状态与标签
    public func updateGalleryInfo(_ galleryInfo: GalleryInfo) {
        update(galleryInfo.gid, persist: true) { $0.copyGalleryInfo(galleryInfo) }
    }

    /// 非本地画廊下载项是否缺少核心展示元数据（如离线恢复或 gdata 失败遗留的裸记录）。
    public nonisolated static func hasIncompleteMetadata(_ info: DownloadInfo) -> Bool {
        guard !isLocalOnly(info), info.gid > 0 else { return false }
        let title = info.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if title.isEmpty || title == String(info.gid)
            || title.hasPrefix(SpiderNaming.downloadDirnamePrefix(gid: info.gid)) {
            return true
        }
        if info.thumb?.isEmpty ?? true { return true }
        if info.category == EhCategory.unknown.rawValue { return true }
        if info.uploader?.isEmpty ?? true { return true }
        if info.posted?.isEmpty ?? true { return true }
        return false
    }

    /// 判断 `GalleryInfo` 是否包含真实元数据（排除仅含 gid/token 的空占位）。
    public nonisolated static func hasPopulatedMetadata(_ info: GalleryInfo) -> Bool {
        !(info.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            || !(info.titleJpn?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            || !(info.thumb?.isEmpty ?? true)
            || info.category != .unknown
            || !(info.uploader?.isEmpty ?? true)
            || !(info.posted?.isEmpty ?? true)
            || info.rating > 0
            || info.simpleTags != nil
    }

    /// 使用详情页或 gdata 获取的画廊信息自动补全残缺的下载项元数据。
    /// 严格保留原有的 `state` / `legacy` / `time` / `label` / `archiveUri`，不覆盖已完整的字段。
    @discardableResult
    public func repairMetadataIfNeeded(from incoming: GalleryInfo) -> Bool {
        guard incoming.gid > 0, let existing = infos[incoming.gid], !Self.isLocalOnly(existing),
              Self.hasPopulatedMetadata(incoming) else { return false }
        if let oldToken = existing.token, !oldToken.isEmpty,
           !incoming.token.isEmpty, oldToken != incoming.token {
            return false
        }
        var updated = existing
        let prefix = SpiderNaming.downloadDirnamePrefix(gid: existing.gid)
        let oldTitle = existing.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let wasBareRecord = (existing.thumb?.isEmpty ?? true)
            && existing.category == EhCategory.unknown.rawValue
            && (existing.uploader?.isEmpty ?? true)
            && (existing.posted?.isEmpty ?? true)
        if let newTitle = incoming.title?.trimmingCharacters(in: .whitespacesAndNewlines), !newTitle.isEmpty,
           oldTitle.isEmpty || oldTitle == String(existing.gid) || oldTitle.hasPrefix(prefix) || wasBareRecord {
            updated.title = newTitle
        }
        if (existing.titleJpn?.isEmpty ?? true), let newJpn = incoming.titleJpn, !newJpn.isEmpty {
            updated.titleJpn = newJpn
        }
        if (existing.token?.isEmpty ?? true), !incoming.token.isEmpty {
            updated.token = incoming.token
        }
        if (existing.thumb?.isEmpty ?? true), let newThumb = incoming.thumb, !newThumb.isEmpty {
            updated.thumb = newThumb
        }
        if existing.category == EhCategory.unknown.rawValue, incoming.category != .unknown {
            updated.category = incoming.category.rawValue
        }
        if (existing.posted?.isEmpty ?? true), let newPosted = incoming.posted, !newPosted.isEmpty {
            updated.posted = newPosted
        }
        if (existing.uploader?.isEmpty ?? true), let newUploader = incoming.uploader, !newUploader.isEmpty {
            updated.uploader = newUploader
        }
        if existing.rating <= 0, incoming.rating > 0 {
            updated.rating = incoming.rating
        }
        if (existing.simpleLanguage?.isEmpty ?? true), let newLang = incoming.simpleLanguage, !newLang.isEmpty {
            updated.simpleLanguage = newLang
        }
        guard updated != existing else { return false }
        storeInfo(updated)
        listRevision &+= 1
        try? database.putDownloadInfo(updated)
        return true
    }

    // MARK: - 停止

    /// 对应 `stopDownloadInternal`（不调 ensureDownload）
    @discardableResult
    private func stopDownloadInternal(_ gid: Int64) -> DownloadInfo? {
        if currentGid == gid { return stopCurrentDownloadInternal() }
        if let i = waitList.firstIndex(of: gid) {
            waitList.remove(at: i)
            yieldedPages[gid] = nil
            update(gid, persist: true) { $0.state = DownloadInfo.stateNone }
            return infos[gid]
        }
        return nil
    }

    /// 对应 `stopCurrentDownloadInternal`
    @discardableResult
    private func stopCurrentDownloadInternal(newState: Int = DownloadInfo.stateNone,
                                             waitForStop: Bool = false) -> DownloadInfo? {
        let gid = currentGid
        releaseCurrentLoader(waitForStop: waitForStop)
        currentGid = nil
        stopSpeedReminder()
        guard let gid else { return nil }
        if newState != DownloadInfo.stateWait { yieldedPages[gid] = nil }
        update(gid, persist: true) { $0.state = newState }
        if let info = infos[gid] { broadcaster.yield(.cancelled(info)) }
        return infos[gid]
    }

    public func stopDownload(_ gid: Int64) {
        if stopDownloadInternal(gid) != nil { ensureDownload() }
    }

    public func stopCurrentDownload() {
        if stopCurrentDownloadInternal() != nil { ensureDownload() }
    }

    public func stopRangeDownload(_ gids: [Int64]) {
        let set = Set(gids)
        if let c = currentGid, set.contains(c) { stopCurrentDownloadInternal() }
        let stopped = waitList.filter { set.contains($0) }
        waitList.removeAll { set.contains($0) }
        for gid in stopped {
            yieldedPages[gid] = nil
            update(gid, persist: true) { $0.state = DownloadInfo.stateNone }
        }
        ensureDownload()
    }

    /// 对应 `stopAllDownload`
    public func stopAllDownload() {
        for gid in waitList { update(gid, persist: true) { $0.state = DownloadInfo.stateNone } }
        waitList.removeAll()
        yieldedPages.removeAll()
        stopCurrentDownloadInternal()
        clearBackgroundQueue()
        isSuspended = false
    }

    // MARK: - 删除

    /// 对应 `deleteDownload`。deleteFiles 为 true 时同时删除下载目录、目录名记录与阅读进度缓存
    public func deleteDownload(_ gid: Int64, deleteFiles: Bool = false) {
        deleteRangeDownload([gid], deleteFiles: deleteFiles)
    }

    public func deleteRangeDownload(_ gids: [Int64], deleteFiles: Bool = false, archiveDirectories: [URL] = []) {
        let set = Set(gids)
        guard !set.isEmpty else { return }
        deletedGids.withLock { $0.formUnion(set) }
        if let c = currentGid, set.contains(c) { stopCurrentDownloadInternal(waitForStop: true) }
        waitList.removeAll { set.contains($0) }

        // 删除前只建一次索引。读取时按名称猜测的目录不能直接用于删除。
        let rows = set.compactMap { infos[$0] }
        let index = deleteFiles && rows.contains(where: { !Self.isLocalArchive($0) })
            ? location.root.flatMap { try? DownloadDirectoryIndex(root: $0, database: database) } : nil
        var archives = Set<URL>()
        var postStopTargets: [(gid: Int64, token: String?, expectedDirname: String?, deleteDir: Bool)] = []
        for info in rows {
            let gid = info.gid
            yieldedPages[gid] = nil
            let mappedDirname = index?.mappedDirname(for: gid) ?? (try? database.downloadDirname(gid: gid))
            // 无论是否同时删磁盘文件，都在单事务内同步删除 DOWNLOADS 与 DOWNLOAD_DIRNAME，避免残留孤儿映射
            try? database.removeDownload(gid: gid)
            removeInfo(gid)
            if deleteFiles || Self.isLocalArchive(info) { spiderInfoCache?.remove(gid: gid) }
            if !Self.isLocalArchive(info) {
                postStopTargets.append((gid: gid, token: info.token, expectedDirname: mappedDirname, deleteDir: deleteFiles))
            }
            guard deleteFiles else { continue }
            if Self.isLocalArchive(info) {
                // 只删除明确记录的压缩包。按同名文件回退仅用于读取。
                if let file = Self.resolvedArchiveURL(for: info, archiveDirectory: nil) {
                    archives.insert(file.standardizedFileURL)
                }
            } else if let dir = try? index?.directory(for: gid) {
                let verified = (try? Self.checkedDirectory(dir, gid: gid, token: info.token)) != nil
                let removableUnfinished = !verified
                    && (index?.isExplicitlyMapped(dir.lastPathComponent, for: gid) ?? false)
                    && Self.isRemovableUnfinishedDirectory(dir)
                if verified || removableUnfinished {
                    try? FileManager.default.removeItem(at: dir)
                }
            }
        }
        order.removeAll { set.contains($0) }

        if !archives.isEmpty {
            let roots = (archiveDirectories + [location.root].compactMap { $0 }).map { $0.standardizedFileURL.path + "/" }
            for info in infos.values where Self.isLocalArchive(info) {
                if let file = Self.resolvedArchiveURL(for: info, archiveDirectory: nil) {
                    archives.remove(file.standardizedFileURL)
                }
            }
            for file in archives where roots.contains(where: { file.path.hasPrefix($0) }) && ImageFiles.isFile(file) {
                try? FileManager.default.removeItem(at: file)
            }
        }

        // 在活跃下载/阅读器彻底退出后，二次清扫竞态期间可能写出的 DOWNLOAD_DIRNAME 与残片目录
        let registry = registry
        let db = database
        let root = location.root
        let cache = spiderInfoCache
        let targets = postStopTargets
        enqueueRegistryOp {
            for gid in set {
                guard (try? db.containDownloadInfo(gid: gid)) == false else { continue }
                await registry.invalidateDownload(gid: gid)
            }
            guard !targets.isEmpty else { return }
            let postIndex: DownloadDirectoryIndex? = root.flatMap { try? DownloadDirectoryIndex(root: $0, database: db) }
            for target in targets {
                guard (try? db.containDownloadInfo(gid: target.gid)) == false else { continue }
                if target.deleteDir, let dir = try? postIndex?.directory(for: target.gid) {
                    let verified = (try? Self.checkedDirectory(dir, gid: target.gid, token: target.token)) != nil
                    let mappedOrExpected = (postIndex?.isExplicitlyMapped(dir.lastPathComponent, for: target.gid) ?? false)
                        || (target.expectedDirname != nil && dir.lastPathComponent == target.expectedDirname)
                    if verified || (mappedOrExpected && Self.isRemovableUnfinishedDirectory(dir)) {
                        try? FileManager.default.removeItem(at: dir)
                    }
                }
                if target.deleteDir {
                    cache?.remove(gid: target.gid)
                }
                try? db.removeDownloadDirname(gid: target.gid)
            }
        }

        ensureDownload()
    }

    // MARK: - 标签

    /// 对应 `changeLabel`（label 必须已存在；nil 为默认）
    public func changeLabel(_ gids: [Int64], to label: String?) {
        if let label, !containLabel(label) { return }
        for gid in gids {
            guard let info = infos[gid], info.label != label else { continue }
            update(gid, persist: true) { $0.label = label }
        }
    }

    public func addLabel(_ label: String?) {
        ensureLabelExists(label)
    }

    /// 对应 `moveLabel`
    public func moveLabel(from: Int, to: Int) {
        guard from != to, labelList.indices.contains(from), labelList.indices.contains(to) else { return }
        try? database.moveDownloadLabel(from: from, to: to)
        labelList = (try? database.allDownloadLabels()) ?? labelList
    }

    /// 对应 `renameLabel`
    public func renameLabel(from: String, to: String) {
        let trimmed = to.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != from, !containLabel(trimmed),
              let i = labelList.firstIndex(where: { $0.label == from }) else { return }
        labelList[i].label = trimmed
        try? database.updateDownloadLabel(labelList[i])
        for gid in order where infos[gid]?.label == from {
            update(gid, persist: true) { $0.label = trimmed }
        }
    }

    /// 对应 `deleteLabel`：该标签下的项移到默认标签
    public func deleteLabel(_ label: String) {
        guard let i = labelList.firstIndex(where: { $0.label == label }) else { return }
        let raw = labelList.remove(at: i)
        try? database.removeDownloadLabel(raw)
        for gid in order where infos[gid]?.label == label {
            update(gid, persist: true) { $0.label = nil }
        }
    }

    // MARK: - 排序

    /// 拖动重排：在某标签（nil 为默认；allLabels 为 true 时在全部列表）内把 from 移到 to。
    /// 对应 `DownloadAdapter.onMoveItem` → `EhDB.moveDownloadInfo`（轮换 TIME）
    public func moveDownload(label: String?, allLabels: Bool = false, from: Int, to: Int) {
        var list = allLabels ? allInfoList : downloadInfoList(label: label)
        guard from != to, list.indices.contains(from), list.indices.contains(to) else { return }
        try? database.moveDownloadInfo(&list, from: from, to: to)
        for item in list {
            update(item.gid) { $0.time = item.time }
        }
        sortOrderByTimeDesc()
    }

    // MARK: - 阅读进度

    /// 对应 `resetAllReadingProgress`：内存中的加载器与下载目录 / 缓存中的 `.ehviewer` 一起重置
    public func resetAllReadingProgress() async {
        let gids = order
        for gid in gids { await registry.resetReadingProgress(gid: gid) }
        let location = location
        let cache = spiderInfoCache
        await Task.detached {
            for gid in gids {
                if let dir = location.existingGalleryDownloadDir(gid: gid) {
                    let file = dir.appendingPathComponent(SpiderNaming.spiderInfoFilename)
                    if var info = SpiderInfo.read(contentsOf: file) {
                        info.startPage = 0
                        try? info.write(to: file)
                        cache?.write(info)
                        continue
                    }
                }
                if var cached = cache?.read(gid: gid) {
                    cached.startPage = 0
                    cache?.write(cached)
                }
            }
        }.value
    }

    // MARK: - 速度（对应 SpeedReminder）

    private func startSpeedReminder(generation: UUID) {
        speed.reset(generation: generation)
        speedTask?.cancel()
        let interval = speedInterval
        speedTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                self.tickSpeed(interval: interval)
            }
        }
    }

    private func stopSpeedReminder() {
        speedTask?.cancel()
        speedTask = nil
        speed.reset(generation: nil)
    }

    private func tickSpeed(interval: Duration) {
        guard let gid = currentGid, let info = infos[gid] else { return }
        let seconds = max(Double(interval.components.seconds) + Double(interval.components.attoseconds) / 1e18, 0.001)
        let (newSpeed, remaining) = speed.tick(seconds: seconds, total: info.total, downloaded: info.downloaded)
        update(gid) {
            $0.speed = newSpeed
            $0.remaining = remaining
        }
        if let info = infos[gid] { broadcaster.yield(.progress(info)) }
    }

    // MARK: - iOS 后台

    /// App 进入后台时调用。保存当前进度；返回是否有下载需要后台时间（App 据此 `beginBackgroundTask`）
    @discardableResult
    public func enterBackground() -> Bool {
        isInBackground = true
        if let gid = currentGid { persist(gid) }
        saveBackgroundQueue()
        return hasActiveDownloads
    }

    private var suspendedQueueURL: URL? {
        spiderInfoCache?.directory.appendingPathComponent("suspended-queue.json")
    }

    /// 后台时间即将耗尽时调用：暂停当前下载并放回队首（状态保持 WAIT），回到前台后自动继续
    public func backgroundTimeWillExpire() {
        guard hasActiveDownloads else { return }
        isSuspended = true
        if let gid = currentGid {
            stopCurrentDownloadInternal(newState: DownloadInfo.stateWait)
            waitList.insert(gid, at: 0)
        }
        saveBackgroundQueue()
    }

    /// 提前保存队首与顺序，即使系统没有给到期回调，重启也能按原顺序补下。
    private func saveBackgroundQueue() {
        let queue = [currentGid].compactMap { $0 } + waitList
        if queue.isEmpty {
            clearBackgroundQueue()
        } else if let url = suspendedQueueURL, let data = try? JSONEncoder().encode(queue) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    private func clearBackgroundQueue() {
        if let url = suspendedQueueURL { try? FileManager.default.removeItem(at: url) }
    }

    /// 回到前台时调用：恢复因后台暂停的下载
    public func enterForeground() {
        isInBackground = false
        clearBackgroundQueue()
        resumeSuspendedQueue()
    }

    /// 系统批准后台续跑时仅恢复已暂停的队列，保持后台标记，并保留上次保存的顺序。
    public func resumeSuspendedQueue() {
        if isSuspended {
            isSuspended = false
            ensureDownload()
        }
    }
}

/// 速度与剩余时间估算（线程安全，供下载事件在后台直接累计字节，不唤醒主线程）。对应 `DownloadManager.SpeedReminder`
final class SpeedReminder: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UUID?
    private var bytesRead: Int64 = 0
    private var _receivedBytes: Int64 = 0
    private var oldSpeed: Int64 = -1
    private var contentLength: [Int: Int64] = [:]
    private var receivedSize: [Int: Int64] = [:]

    var receivedBytes: Int64 {
        lock.withLock { _receivedBytes }
    }

    /// 各个并发页分别计算，不把未知大小、重传字节或计时器滴答算成新的完成页。
    var partialPageProgress: Double {
        lock.withLock {
            receivedSize.reduce(0) { sum, entry in
                guard let length = contentLength[entry.key], length > 0 else { return sum }
                return sum + min(Double(entry.value) / Double(length), 0.9999)
            }
        }
    }

    func reset(generation: UUID? = nil) {
        lock.withLock {
            self.generation = generation
            _receivedBytes = 0
            bytesRead = 0
            oldSpeed = -1
            contentLength.removeAll()
            receivedSize.removeAll()
        }
    }

    func onDownload(generation: UUID? = nil, index: Int, contentLength length: Int64, receivedSize received: Int64) {
        lock.withLock {
            if let generation, self.generation != generation { return }
            guard received > 0 else {
                contentLength.removeValue(forKey: index)
                receivedSize.removeValue(forKey: index)
                return
            }
            let last = receivedSize[index] ?? 0
            let delta = received >= last ? received - last : received
            bytesRead += delta
            _receivedBytes += delta
            contentLength[index] = length
            receivedSize[index] = received
        }
    }

    func onDone(index: Int) {
        lock.withLock {
            contentLength.removeValue(forKey: index)
            receivedSize.removeValue(forKey: index)
        }
    }

    func onFinish() {
        lock.withLock {
            contentLength.removeAll()
            receivedSize.removeAll()
        }
    }

    /// 返回 (速度 B/s, 剩余毫秒；-1 未知)
    func tick(seconds: Double, total: Int, downloaded: Int) -> (Int64, Int64) {
        lock.withLock {
            var newSpeed = Int64(Double(bytesRead) / seconds)
            if oldSpeed != -1 {
                newSpeed = Int64(Double(oldSpeed) + (Double(newSpeed) - Double(oldSpeed)) * 0.75)
            }
            oldSpeed = newSpeed
            bytesRead = 0

            var remaining: Int64 = -1
            if total <= 0 {
                remaining = -1
            } else if newSpeed == 0 {
                remaining = 300 * 24 * 60 * 60 * 1000
            } else {
                var downloadingCount: Int64 = 0
                var lengthSum: Int64 = 0
                var totalSize: Int64 = 0
                for (index, length) in contentLength where length > 0 {
                    let received = min(receivedSize[index] ?? 0, length)
                    downloadingCount += 1
                    lengthSum += length
                    totalSize += length - received
                }
                if downloadingCount != 0 {
                    let pendingPages = max(Int64(total) - Int64(downloaded) - downloadingCount, 0)
                    totalSize += lengthSum * pendingPages / downloadingCount
                    remaining = max(totalSize, 0) / newSpeed * 1000
                }
            }
            return (newSpeed, remaining)
        }
    }
}
