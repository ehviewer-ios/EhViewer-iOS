import EhNetwork
import Foundation

/// 归档下载事件。对应 `ArchiverDownloader.Listener`
public enum ArchiverEvent: Sendable, Hashable {
    case progress(ArchiverProgress)
    case success(gid: Int64, taskId: Int64, zip: URL)
    /// 下载或导入失败
    case failure(gid: Int64, taskId: Int64, error: String)
    case cancelled(gid: Int64, taskId: Int64)
    /// 解压导入完成
    case imported(gid: Int64, taskId: Int64)
}

/// 对应 `ArchiverDownloader.Progress`
public struct ArchiverProgress: Sendable, Hashable {
    public var gid: Int64
    public var taskId: Int64
    public var downloaded: Int64
    /// 总字节；未知为 0
    public var total: Int64
    /// B/s
    public var speed: Int64
    public var paused: Bool
    /// 剩余毫秒；未知为 -1
    public var remaining: Int64
}

/// 归档 zip 下载器（应用内下载，支持暂停 / 断点续传 / 启动后恢复）。对应 Android `download/ArchiverDownloader.kt`
/// （+ `ArchiverDownloadService` 的进度状态；通知由 App 层根据事件发送）。
///
/// - zip 保存在 `directory/{fileName}.zip`；任务状态持久化在 `directory/pending.json`（对应 Settings 中的 archiver_* 键）
/// - 续传时发送 `Range: bytes=offset-`；206 追加、200 重新开始、416 且文件已完整视为成功
/// - 下载完成后调用 `completion`（App 中通常为 `DownloadManager.importDownloadedArchive`）
public actor ArchiverDownloader {
    /// 持久化的任务
    public struct TaskRecord: Codable, Sendable, Hashable {
        public var taskId: Int64
        public var galleryInfo: GalleryInfo
        public var url: String
        public var fileName: String
        public var paused: Bool
        public var total: Int64
    }

    public typealias Completion = @Sendable (_ zip: URL, _ info: GalleryInfo, _ taskId: Int64) async throws -> Void

    private final class ActiveTask {
        var record: TaskRecord
        var task: Task<Void, Never>?
        var downloaded: Int64 = 0
        var speed: Int64 = 0
        var lastNotifyAt: ContinuousClock.Instant?
        var lastSpeedAt = ContinuousClock.now
        var bytesSinceSpeed: Int64 = 0
        init(record: TaskRecord) { self.record = record }
    }

    static let notifyInterval: Duration = .milliseconds(500)

    public let provider: any ArchiveProvider
    public let directory: URL
    private let stateFile: URL
    private var completion: Completion?
    private var active: [Int64: ActiveTask] = [:]
    private var importingGids: Set<Int64> = []
    private var suspendedGids: Set<Int64> = []
    private let runningFlag = LockedBox<Bool>(false)
    private var nextTaskId: Int64
    private let broadcaster = EventBroadcaster<ArchiverEvent>()

    public init(provider: any ArchiveProvider, directory: URL, completion: Completion? = nil) {
        self.provider = provider
        self.directory = directory
        stateFile = directory.appendingPathComponent("pending.json")
        self.completion = completion
        nextTaskId = Int64(Date().timeIntervalSince1970 * 1000)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    public nonisolated var events: AsyncStream<ArchiverEvent> { broadcaster.subscribe() }

    public func setCompletion(_ completion: Completion?) {
        self.completion = completion
    }

    public func zipURL(fileName: String) -> URL { directory.appendingPathComponent(fileName + ".zip") }

    /// 对应 `getProgress`
    public func progress(gid: Int64) -> ArchiverProgress? {
        active[gid].map(makeProgress)
    }

    public var activeGids: [Int64] { Array(active.keys) }
    /// 手动暂停的归档仍显示在列表中，但不占用后台运行时间。
    public var hasRunningTasks: Bool { active.values.contains { !$0.record.paused && !suspendedGids.contains($0.record.galleryInfo.gid) } || !importingGids.isEmpty }
    /// 无 actor 跳转的运行态快照，供 `didEnterBackground()` 同步判断是否需要立即申请后台时间。
    public nonisolated var hasRunningTasksSnapshot: Bool { runningFlag.get }
    /// 是否正处于解压导入阶段
    public func isImporting(gid: Int64) -> Bool { importingGids.contains(gid) }

    private func refreshRunningFlag() {
        let running = hasRunningTasks
        runningFlag.withLock { $0 = running }
    }

    // MARK: - 持久化（对应 Settings.putArchiverDownload*）

    private func loadRecords() -> [TaskRecord] {
        guard let data = try? Data(contentsOf: stateFile),
              let list = try? JSONDecoder().decode([TaskRecord].self, from: data) else { return [] }
        return list
    }

    private func saveRecords() {
        let list = active.values.map(\.record).sorted { $0.taskId < $1.taskId }
        if list.isEmpty {
            try? FileManager.default.removeItem(at: stateFile)
            return
        }
        if let data = try? JSONEncoder().encode(list) { try? data.write(to: stateFile, options: .atomic) }
    }

    // MARK: - 控制

    /// 对应 `start`：开始新任务（同 gid 的旧任务先取消）。返回 taskId
    @discardableResult
    public func start(_ info: GalleryInfo, url: String, fileName: String? = nil) -> Int64 {
        cancel(gid: info.gid)
        nextTaskId += 1
        var name = ArchiveExtractor.createFileName(fileName ?? info.title, gid: info.gid)
        if name.isEmpty || name == "." || name == ".." {
            name = ArchiveExtractor.createFileName(nil, gid: info.gid)
        }
        // 与其他活动任务重名时拼入 gid，避免互相覆写 .zip
        if active.values.contains(where: { $0.record.fileName == name }) {
            let suffix = "_\(info.gid)"
            name = ArchiveExtractor.truncateUTF8(name, maxBytes: max(1, ArchiveExtractor.maxArchiverBasenameUTF8Bytes - suffix.utf8.count)) + suffix
        }
        let record = TaskRecord(taskId: nextTaskId, galleryInfo: info, url: url, fileName: name, paused: false, total: 0)
        let t = ActiveTask(record: record)
        suspendedGids.remove(info.gid)
        active[info.gid] = t
        refreshRunningFlag()
        saveRecords()
        run(t, resume: false)
        return record.taskId
    }

    /// 对应 `pause`
    public func pause(gid: Int64) {
        guard !importingGids.contains(gid), let t = active[gid], !t.record.paused else { return }
        suspendedGids.remove(gid)
        t.record.paused = true
        t.speed = 0
        refreshRunningFlag()
        saveRecords()
        t.task?.cancel()
        publish(t, force: true)
    }

    /// 对应 `resume`
    public func resume(gid: Int64) {
        guard !importingGids.contains(gid), let t = active[gid], t.record.paused else { return }
        suspendedGids.remove(gid)
        t.record.paused = false
        refreshRunningFlag()
        saveRecords()
        run(t, resume: true)
    }

    /// 对应 `cancel`：停止并删除 zip（正在解压导入时禁止中途删除 zip）
    public func cancel(gid: Int64) {
        guard !importingGids.contains(gid), let t = active.removeValue(forKey: gid) else { return }
        suspendedGids.remove(gid)
        refreshRunningFlag()
        t.task?.cancel()
        t.task = nil
        try? FileManager.default.removeItem(at: zipURL(fileName: t.record.fileName))
        saveRecords()
        broadcaster.yield(.cancelled(gid: gid, taskId: t.record.taskId))
    }

    /// 系统后台时间耗尽时挂起活动中的归档下载，保留已下载片段并在回到前台/后台续传时自动恢复。
    public func backgroundTimeWillExpire() async {
        var tasksToAwait: [Task<Void, Never>] = []
        for (gid, t) in active where !t.record.paused && !importingGids.contains(gid) {
            suspendedGids.insert(gid)
            t.speed = 0
            if let task = t.task {
                task.cancel()
                tasksToAwait.append(task)
            }
            publish(t, force: true)
        }
        refreshRunningFlag()
        for task in tasksToAwait { await task.value }
    }

    /// 回到前台或系统唤醒后台续传时恢复此前因后台时间耗尽被挂起的归档任务。
    public func enterForeground() {
        guard !suspendedGids.isEmpty else { return }
        let pending = suspendedGids
        suspendedGids.removeAll()
        for gid in pending {
            guard let t = active[gid], !t.record.paused, !importingGids.contains(gid) else { continue }
            run(t, resume: true)
        }
        refreshRunningFlag()
    }

    /// 对应 `resumePending`：App 启动后恢复未完成任务（暂停的保持暂停）
    public func resumePending() async {
        let records = loadRecords()
        var readyToImport: [(ActiveTask, URL)] = []
        var toRun: [ActiveTask] = []
        var toFail: [TaskRecord] = []
        // 先全部登记进 active，避免处理首条已完成任务时把其余未处理记录从 pending.json 抹掉
        for record in records where active[record.galleryInfo.gid] == nil {
            let t = ActiveTask(record: record)
            let zip = zipURL(fileName: record.fileName)
            let size = ImageFiles.fileSize(zip)
            if FileManager.default.fileExists(atPath: zip.path), record.total > 0, size >= record.total {
                t.downloaded = size
                active[record.galleryInfo.gid] = t
                readyToImport.append((t, zip))
            } else if record.url.isEmpty {
                toFail.append(record)
            } else {
                active[record.galleryInfo.gid] = t
                if record.paused {
                    t.downloaded = size
                    publish(t, force: true)
                } else {
                    toRun.append(t)
                }
            }
        }
        refreshRunningFlag()
        saveRecords()
        for r in toFail {
            broadcaster.yield(.failure(gid: r.galleryInfo.gid, taskId: r.taskId, error: SpiderMessages.unknown))
        }
        for t in toRun {
            run(t, resume: true)
        }
        for (t, zip) in readyToImport {
            await succeed(t, zip: zip)
        }
    }

    // MARK: - 下载

    private func makeProgress(_ t: ActiveTask) -> ArchiverProgress {
        var remaining: Int64 = -1
        if !t.record.paused, t.record.total > 0, t.speed > 0 {
            let left = t.record.total - t.downloaded
            remaining = left <= 0 ? 0 : left * 1000 / t.speed
        }
        return ArchiverProgress(gid: t.record.galleryInfo.gid, taskId: t.record.taskId, downloaded: t.downloaded,
                                total: t.record.total, speed: t.speed, paused: t.record.paused, remaining: remaining)
    }

    private func publish(_ t: ActiveTask, force: Bool) {
        let now = ContinuousClock.now
        if !force, let last = t.lastNotifyAt, now - last < Self.notifyInterval { return }
        let elapsed = now - t.lastSpeedAt
        let ms = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
        if ms > 0 { t.speed = t.record.paused ? 0 : Int64(Double(t.bytesSinceSpeed) * 1000 / ms) }
        t.bytesSinceSpeed = 0
        t.lastSpeedAt = now
        t.lastNotifyAt = now
        broadcaster.yield(.progress(makeProgress(t)))
    }

    private func onBytes(_ gid: Int64, taskId: Int64, downloaded: Int64, expectedTotal: Int64? = nil, offset: Int64 = 0) {
        guard let t = active[gid], t.record.taskId == taskId else { return }
        // 续传（offset > 0）时服务器可能忽略 Range 返回 HTTP 200（完整 Content-Length），
        // 不得用 offset + total 覆盖已知的 record.total，否则中断时无法识别 200 并会拼坏 .zip。
        if let expectedTotal, expectedTotal > 0, (offset == 0 || t.record.total == 0), t.record.total != expectedTotal {
            t.record.total = expectedTotal
            saveRecords()
        }
        let clamped = t.record.total > 0 ? min(downloaded, t.record.total) : downloaded
        if clamped > t.downloaded {
            t.bytesSinceSpeed += clamped - t.downloaded
            t.downloaded = clamped
        }
        publish(t, force: false)
    }

    /// 从 Content-Range（"bytes a-b/total"）或 offset + Content-Length 得到总大小。对应 `resolveTotal`
    static func resolveTotal(contentRange: String?, offset: Int64, contentLength: Int64?) -> Int64 {
        if let cr = contentRange, let slash = cr.lastIndex(of: "/") {
            let s = cr[cr.index(after: slash)...].trimmingCharacters(in: .whitespaces)
            if s != "*", let v = Int64(s), v > 0 { return v }
        }
        if let cl = contentLength, cl > 0 { return offset + cl }
        return 0
    }

    private func run(_ t: ActiveTask, resume: Bool) {
        // 等上一次请求（暂停时被取消）把已下载部分写回 zip 之后再计算续传位置
        let previous = t.task
        let gid = t.record.galleryInfo.gid, taskId = t.record.taskId
        t.task = Task {
            await previous?.value
            await self.begin(gid: gid, taskId: taskId, resume: resume)
        }
    }

    private func begin(gid: Int64, taskId: Int64, resume: Bool) async {
        guard let t = active[gid], t.record.taskId == taskId, !t.record.paused, !suspendedGids.contains(gid), !Task.isCancelled else { return }
        let zip = zipURL(fileName: t.record.fileName)
        let fm = FileManager.default
        if !resume { try? fm.removeItem(at: zip) }
        let offset = resume && fm.fileExists(atPath: zip.path) ? ImageFiles.fileSize(zip) : 0
        t.downloaded = offset
        t.speed = 0
        t.bytesSinceSpeed = 0
        t.lastSpeedAt = .now
        t.lastNotifyAt = nil
        await download(t.record, zip: zip, offset: offset)
    }

    /// 单次请求。响应体写入 chunk 文件；为了暂停时保留已下载部分，首次回调时给 chunk 建一个硬链接
    private func download(_ record: TaskRecord, zip: URL, offset: Int64) async {
        let gid = record.galleryInfo.gid
        let taskId = record.taskId
        let fm = FileManager.default
        // 临时文件按任务隔离，旧请求的取消回调不能删除重下的文件。长标题也不占用后缀空间。
        let chunk = directory.appendingPathComponent("\(taskId).zip.part")
        let keep = directory.appendingPathComponent("\(taskId).zip.keep")
        try? fm.removeItem(at: chunk)
        try? fm.removeItem(at: keep)
        let linked = LockedBox<UInt64?>(nil)
        let chunkTotal = LockedBox<Int64?>(nil)
        let lastDispatch = LockedBox<ContinuousClock.Instant>(.now - .seconds(1))

        var response: ArchiveDownloadResponse?
        var failure: Error?
        do {
            response = try await provider.downloadArchive(url: record.url, to: chunk, offset: offset) { received, total in
                // 302 跳转后会重建 chunk（inode 变化），检测 inode 变化时更新硬链接，避免 keep 指向重定向正文
                let currentInode = (try? FileManager.default.attributesOfItem(atPath: chunk.path)[.systemFileNumber] as? NSNumber)?.uint64Value
                let shouldLink = linked.withLock { prev -> Bool in
                    guard let currentInode, prev != currentInode else { return false }
                    prev = currentInode
                    return true
                }
                if shouldLink {
                    try? FileManager.default.removeItem(at: keep)
                    try? FileManager.default.linkItem(at: chunk, to: keep)
                }
                let totalChanged = chunkTotal.withLock { prev -> Bool in
                    let changed = prev != total && total != nil
                    prev = total
                    return changed
                }
                let shouldReport = lastDispatch.withLock { prev -> Bool in
                    let now = ContinuousClock.now
                    if totalChanged || now - prev >= .milliseconds(150) {
                        prev = now
                        return true
                    }
                    return false
                }
                if shouldReport {
                    let expectedTotal: Int64?
                    if let total, total > 0 {
                        expectedTotal = offset == 0 ? total : offset + total
                    } else {
                        expectedTotal = nil
                    }
                    Task { await self.onBytes(gid, taskId: taskId, downloaded: offset + received, expectedTotal: expectedTotal, offset: offset) }
                }
            }
        } catch {
            failure = error
        }

        guard let t = active[gid], t.record.taskId == taskId else {
            try? fm.removeItem(at: chunk)
            try? fm.removeItem(at: keep)
            return
        }
        // 暂停 / 取消：保留已下载部分（排除 HTML 错误页）
        if failure != nil || Task.isCancelled {
            let partial = fm.fileExists(atPath: keep.path) ? keep : (fm.fileExists(atPath: chunk.path) ? chunk : nil)
            if let partial, Self.looksLikeZipOrContinuation(partial, offset: offset) {
                let total = chunkTotal.get
                if offset == 0, let total, total > 0, t.record.total == 0 {
                    t.record.total = total
                    saveRecords()
                }
                let known = t.record.total
                if offset == 0 || (known > 0 && total.map({ $0 + offset == known }) ?? false) {
                    Self.append(partial, to: zip, replace: offset == 0, moveOnReplace: true)
                } else if known > 0, total == known {
                    // 服务器忽略了 Range，返回了完整文件
                    Self.append(partial, to: zip, replace: true, moveOnReplace: true)
                }
            }
            try? fm.removeItem(at: chunk)
            try? fm.removeItem(at: keep)
            if t.record.paused || suspendedGids.contains(gid) {
                t.downloaded = ImageFiles.fileSize(zip)
                publish(t, force: true)
                return
            }
            if let failure, !(failure is CancellationError), (failure as? EhError) != .cancelled {
                fail(t, SpiderMessages.readable(failure))
            }
            return
        }
        try? fm.removeItem(at: keep)
        guard let response else { return }

        if response.statusCode == 416 {
            try? fm.removeItem(at: chunk)
            let total = t.record.total
            if fm.fileExists(atPath: zip.path), total > 0, ImageFiles.fileSize(zip) >= total {
                await succeed(t, zip: zip)
            } else {
                fail(t, "HTTP 416")
            }
            return
        }
        guard (200 ..< 300).contains(response.statusCode) else {
            try? fm.removeItem(at: chunk)
            fail(t, "HTTP \(response.statusCode)")
            return
        }
        // 200 且 offset > 0：服务器不支持续传，重新开始（Android 会 toast 提示）
        let restart = response.statusCode == 200 && offset > 0
        let writeOffset = restart ? 0 : offset
        let total = Self.resolveTotal(contentRange: response.contentRange, offset: writeOffset,
                                      contentLength: response.contentLength)
        if total > 0 { t.record.total = total }
        guard Self.append(chunk, to: zip, replace: writeOffset == 0, moveOnReplace: true) else {
            try? fm.removeItem(at: chunk)
            fail(t, SpiderMessages.writeFailed)
            return
        }
        try? fm.removeItem(at: chunk)
        t.downloaded = ImageFiles.fileSize(zip)
        if t.record.total > 0, t.downloaded < t.record.total {
            fail(t, SpiderMessages.incomplete)
            return
        }
        await succeed(t, zip: zip)
    }

    /// 粗检首段内容：从头下载时如果内容以 `<` 开头（HTML 错误/重定向页），不写入 .zip 避免损坏续传
    private static func looksLikeZipOrContinuation(_ file: URL, offset: Int64) -> Bool {
        guard offset == 0 else { return true }
        guard let h = try? FileHandle(forReadingFrom: file),
              let head = try? h.read(upToCount: 16), !head.isEmpty else { return false }
        try? h.close()
        // 跳过前导空白后若是 '<' 极可能是 HTML 错误页
        if let first = head.first(where: { $0 != 0x20 && $0 != 0x09 && $0 != 0x0A && $0 != 0x0D }), first == 0x3C {
            return false
        }
        return true
    }

    /// 把 src 追加到 dst（replace 时优先直接移动，避免大归档 2× 磁盘占用）
    @discardableResult
    static func append(_ src: URL, to dst: URL, replace: Bool, moveOnReplace: Bool = false) -> Bool {
        let fm = FileManager.default
        if replace || !fm.fileExists(atPath: dst.path) {
            try? fm.removeItem(at: dst)
            do {
                if moveOnReplace {
                    try fm.moveItem(at: src, to: dst)
                } else {
                    try fm.copyItem(at: src, to: dst)
                }
                return true
            } catch {
                return false
            }
        }
        guard let out = try? FileHandle(forWritingTo: dst), let input = try? FileHandle(forReadingFrom: src) else { return false }
        defer {
            try? out.close()
            try? input.close()
        }
        do {
            _ = try out.seekToEnd()
            while let data = try input.read(upToCount: 1 << 20), !data.isEmpty {
                try out.write(contentsOf: data)
            }
            return true
        } catch {
            return false
        }
    }

    private func fail(_ t: ActiveTask, _ message: String) {
        let gid = t.record.galleryInfo.gid
        active.removeValue(forKey: gid)
        suspendedGids.remove(gid)
        importingGids.remove(gid)
        refreshRunningFlag()
        try? FileManager.default.removeItem(at: zipURL(fileName: t.record.fileName))
        saveRecords()
        broadcaster.yield(.failure(gid: gid, taskId: t.record.taskId, error: message))
    }

    private func succeed(_ t: ActiveTask, zip: URL) async {
        // 解压导入期间保持在 active 中，便于下载页与后台任务可见；导入结束后再移除并落盘
        publish(t, force: true)
        await complete(t.record, zip: zip)
    }

    private func complete(_ record: TaskRecord, zip: URL) async {
        let gid = record.galleryInfo.gid
        guard active[gid]?.record.taskId == record.taskId else { return }
        importingGids.insert(gid)
        refreshRunningFlag()
        broadcaster.yield(.success(gid: gid, taskId: record.taskId, zip: zip))
        guard let completion else {
            importingGids.remove(gid)
            active.removeValue(forKey: gid)
            refreshRunningFlag()
            saveRecords()
            return
        }
        do {
            try await completion(zip, record.galleryInfo, record.taskId)
            importingGids.remove(gid)
            // 导入期间同一画廊可能已经重启，旧任务不能清理新任务或它的同名文件。
            guard active[gid]?.record.taskId == record.taskId else {
                refreshRunningFlag()
                return
            }
            active.removeValue(forKey: gid)
            suspendedGids.remove(gid)
            refreshRunningFlag()
            try? FileManager.default.removeItem(at: zip)
            saveRecords()
            broadcaster.yield(.imported(gid: gid, taskId: record.taskId))
        } catch {
            importingGids.remove(gid)
            guard active[gid]?.record.taskId == record.taskId else {
                refreshRunningFlag()
                return
            }
            active.removeValue(forKey: gid)
            suspendedGids.remove(gid)
            refreshRunningFlag()
            try? FileManager.default.removeItem(at: zip)
            saveRecords()
            broadcaster.yield(.failure(gid: gid, taskId: record.taskId, error: SpiderMessages.readable(error)))
        }
    }
}
