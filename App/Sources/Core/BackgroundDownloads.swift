import UIKit
import BackgroundTasks
import Observation
import EhStorage
import EhSpider

/// 后台下载运行状态与队列统计（供锁屏任务与应用内“下载”页总览卡共享）
@MainActor @Observable
final class BackgroundDownloadStatus {
    enum State: Equatable {
        case idle
        case continuedRunning
        case continuedPending
        case continuedDisabled
        case continuedUnavailable
        case foregroundOnly
        case suspendedBySystem
    }

    var state: State = .idle
    var batchTotal = 0
    var batchCompleted = 0
    var batchFailed = 0
    /// 按页数 / 字节加权后的本轮总进度（0...1）
    var overallFraction: Double = 0
    /// 正在解压导入的归档 gid
    var importingArchiveGids: Set<Int64> = []
    /// 后台曾被系统提前暂停时的简要提示（回到应用继续后可展示，本轮结束后清除）
    var lastSuspendedNotice: String?

    func resetBatch() {
        batchTotal = 0
        batchCompleted = 0
        batchFailed = 0
        overallFraction = 0
        importingArchiveGids.removeAll()
        lastSuspendedNotice = nil
        state = .idle
    }
}

/// 下载的后台续跑。
///
/// - iOS 26+：有下载时申请“持续处理任务”（`BGContinuedProcessingTask`）。切到后台后系统允许继续运行，
///   并在锁屏 / 灵动岛显示详细进度（队列序号、页数、速率、预计剩余时间，支持隐私模式隐藏标题）。
///   下载逻辑原样运行，域前置、DoH、代理照常生效。
///   任务在 App 位于前台时提交：开始下载时、回到前台时，以及即将离开 App 时（如果还没有任务）。
/// - 没有持续处理任务时（iOS 17–25、设置关闭、系统拒绝或提前结束）：进入后台申请有限的后台时间；
///   时间耗尽时暂停并登记 BGProcessingTask，系统在合适时机（通常是充电 + 联网）唤醒后继续，回到前台也会继续。
@MainActor
enum BackgroundDownloads {
    private static let bundleID = Bundle.main.bundleIdentifier ?? "EhViewer"
    /// 后台处理任务的标识，Info.plist 中声明为 `$(PRODUCT_BUNDLE_IDENTIFIER).download`。
    /// 从 Info.plist 读取，签名工具改了 Bundle ID（Info.plist 中的标识不会跟着改）后也与声明一致
    static let taskIdentifier: String = {
        let permitted = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String]
        return permitted?.first { $0.hasSuffix(".download") } ?? "\(bundleID).download"
    }()
    /// 持续处理任务的标识前缀，Info.plist 中声明为 `$(PRODUCT_BUNDLE_IDENTIFIER).continuedDownload.*`。
    /// 系统要求以 Bundle ID 开头，所以签名工具改了 Bundle ID 后无法使用（注册失败，退回有限的后台时间）
    static let continuedIdentifierPrefix = "\(bundleID).continuedDownload"
    /// 设置：切到后台后继续下载（UserDefaults，默认开启）
    static let continuedEnabledKey = "download_continue_in_background"
    /// 设置：锁屏卡片与后台通知中隐藏画廊标题（未显式设置时随应用锁 / 隐私遮罩 / 隐藏下载自动开启）
    static let hideLockScreenTitlesKey = "download_hide_lockscreen_titles"

    /// 供 UI 观察的后台下载状态与统计
    static let status = BackgroundDownloadStatus()

    private static var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private static var limitedMonitor: Task<Void, Never>?
    private static weak var model: AppModel?
    private static var archiveTitles: [Int64: String] = [:]
    private static var continuedRegistrationFailed = false
    private static var recoveryScheduled = false
    /// 同时只有一个后台处理任务持有队列。前台或持续处理任务接管后，旧的到期回调不再暂停下载。
    private static var finishProcessing: (() -> Void)?

    static var isContinuedEnabled: Bool {
        UserDefaults.standard.object(forKey: continuedEnabledKey) as? Bool ?? true
    }

    /// 锁屏卡片与后台通知是否隐藏具体画廊标题
    static func shouldHideTitlesOnLockScreen(model: AppModel) -> Bool {
        if let explicit = UserDefaults.standard.object(forKey: hideLockScreenTitlesKey) as? Bool {
            return explicit
        }
        return model.settings.enableFingerprint
            || model.settings.enabledSecurity
            || model.settings.hideDownloadFiles
    }

    static func setHideTitlesOnLockScreen(_ hidden: Bool) {
        UserDefaults.standard.set(hidden, forKey: hideLockScreenTitlesKey)
        model?.settingsDidChange()
    }

    /// 必须在 App 启动完成前调用（App.init 中）
    static func register(model: AppModel) {
        Self.model = model
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskIdentifier, using: nil) { task in
            guard let task = task as? BGProcessingTask else { task.setTaskCompleted(success: false); return }
            Task { @MainActor in handle(task) }
        }
        observeDownloads()
    }

    // MARK: 持续处理任务

    /// 持续处理任务是否正在运行（运行时不需要后台时间，也不能在 30 秒后暂停下载）
    static var isContinuedRunning: Bool {
        if #available(iOS 26, *) { return ContinuedDownloadSession.current != nil }
        return false
    }

    /// 归档解压时仍需后台时间，手动暂停的归档无需继续运行。
    static func hasActiveArchives(_ model: AppModel) async -> Bool {
        await model.archiver.hasRunningTasks || !status.importingArchiveGids.isEmpty
    }

    /// 刷新后台运行状态标记（供设置切换或空闲时同步）
    static func refreshStatusState(hasActive: Bool) {
        guard hasActive else {
            if !isContinuedRunning { status.resetBatch() }
            return
        }
        if #available(iOS 26, *) {
            if ContinuedDownloadSession.current != nil {
                status.state = .continuedRunning
            } else if !isContinuedEnabled {
                status.state = .continuedDisabled
            } else if continuedRegistrationFailed {
                status.state = .continuedUnavailable
            } else if ContinuedDownloadSession.hasPending {
                status.state = .continuedPending
            } else if status.state != .suspendedBySystem {
                status.state = .continuedPending
            }
        } else {
            status.state = .foregroundOnly
        }
    }

    /// 下载从无到有时（开始下载、恢复下载）申请持续处理任务；全部结束后清理尚未启动的挂起请求
    private static func observeDownloads() {
        guard let model else { return }
        withObservationTracking {
            _ = model.downloads.hasActiveDownloads
        } onChange: {
            Task { @MainActor in
                let hasArchives = await hasActiveArchives(model)
                let hasActive = model.downloads.hasActiveDownloads || hasArchives
                if hasActive {
                    refreshStatusState(hasActive: true)
                    if UIApplication.shared.applicationState == .active {
                        requestContinuedProcessing(reason: "downloads")
                    }
                } else {
                    endBackgroundTask()
                    DownloadNotifier.shared.setRecoveryProgress(nil)
                    cancelRecovery()
                    if #available(iOS 26, *) {
                        ContinuedDownloadSession.cancelPendingIfIdle()
                        ContinuedDownloadSession.current?.finishIfIdle()
                    }
                    refreshStatusState(hasActive: false)
                }
                observeDownloads()
            }
        }
    }

    /// 开始归档下载时登记标题并补交持续处理任务
    static func archiveStarted(gid: Int64? = nil, title: String? = nil) {
        if let gid, let title, !title.isEmpty {
            archiveTitles[gid] = title
        }
        refreshStatusState(hasActive: true)
        guard UIApplication.shared.applicationState == .active else { return }
        requestContinuedProcessing(reason: "archiver")
    }

    /// 归档完成、失败、取消或暂停时检查队列是否全部空闲，及时回收后台任务与挂起请求
    static func archiveQueueDidChange() {
        guard let model else { return }
        Task { @MainActor in
            let hasArchives = await hasActiveArchives(model)
            let hasActive = model.downloads.hasActiveDownloads || hasArchives
            if hasActive {
                refreshStatusState(hasActive: true)
            } else {
                await DownloadNotifier.shared.flushPendingNotifications()
                endBackgroundTask()
                DownloadNotifier.shared.setRecoveryProgress(nil)
                cancelRecovery()
                if #available(iOS 26, *) {
                    ContinuedDownloadSession.cancelPendingIfIdle()
                    ContinuedDownloadSession.current?.finishIfIdle()
                }
                refreshStatusState(hasActive: false)
            }
        }
    }

    /// 更新归档解压导入状态（供系统卡片与下载页总览实时区分“下载中”与“正在解压导入”）
    static func setArchiveImporting(_ gid: Int64, importing: Bool) {
        if importing {
            status.importingArchiveGids.insert(gid)
        } else {
            status.importingArchiveGids.remove(gid)
        }
    }

    static func archiveTitle(for gid: Int64, model: AppModel) -> String {
        if let cached = archiveTitles[gid], !cached.isEmpty { return cached }
        if let info = model.downloads.downloadInfo(gid) {
            let t = model.title(of: info.galleryInfo)
            archiveTitles[gid] = t
            return t
        }
        if let h = (try? model.database.allHistory())?.first(where: { $0.gid == gid }) {
            let t = model.title(of: h.galleryInfo)
            archiveTitles[gid] = t
            return t
        }
        return "画廊 \(gid)"
    }

    static func markContinuedRegistrationFailed() {
        continuedRegistrationFailed = true
        status.state = .continuedUnavailable
    }

    /// 即将离开 App（scenePhase 变为 inactive）：还有下载而没有任务时补交
    static func willResignActive() {
        requestContinuedProcessing(reason: "resign")
    }

    private static func requestContinuedProcessing(reason: String) {
        guard let model else { return }
        guard isContinuedEnabled else {
            Task { @MainActor in
                let hasArchives = await hasActiveArchives(model)
                refreshStatusState(hasActive: model.downloads.hasActiveDownloads || hasArchives)
            }
            return
        }
        if #available(iOS 26, *) {
            Task { @MainActor in
                let hasArchives = await hasActiveArchives(model)
                ContinuedDownloadSession.submitIfNeeded(model: model, hasArchives: hasArchives, reason: reason)
                refreshStatusState(hasActive: model.downloads.hasActiveDownloads || hasArchives)
            }
        } else {
            Task { @MainActor in
                let hasArchives = await hasActiveArchives(model)
                refreshStatusState(hasActive: model.downloads.hasActiveDownloads || hasArchives)
            }
        }
    }

    /// 设置重新开启时，若当前有活跃下载则立即补交持续处理任务
    static func startContinuedProcessingIfNeeded() {
        requestContinuedProcessing(reason: "settings")
    }

    /// 设置关闭时结束正在运行的任务并取消尚未拉起的挂起请求
    static func stopContinuedProcessing() {
        if #available(iOS 26, *) {
            ContinuedDownloadSession.cancelPendingIfIdle(force: true)
            ContinuedDownloadSession.current?.stop()
        }
        if let model {
            Task { @MainActor in
                let hasArchives = await hasActiveArchives(model)
                refreshStatusState(hasActive: model.downloads.hasActiveDownloads || hasArchives)
            }
        }
    }

    // MARK: 前后台

    static func didEnterBackground() {
        guard let model else { return }
        model.downloads.enterBackground()
        let needsArchiveTime = model.archiver.hasRunningTasksSnapshot || !status.importingArchiveGids.isEmpty
        let needsTime = model.downloads.hasActiveDownloads || needsArchiveTime
        log("进入后台：\(needsTime ? "有下载" : "无下载")\(isContinuedRunning ? "，持续处理任务运行中" : "")")
        guard needsTime, finishProcessing == nil else { return }
        // 同步登记后台处理任务并申请有限后台时间，避免进入后台后异步 Task 尚未运行就被系统挂起。
        schedule()
        guard backgroundTask == .invalid, !isContinuedRunning else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "download") {
            // 期间持续处理任务开始运行了：不暂停
            if isContinuedRunning || finishProcessing != nil || UIApplication.shared.applicationState == .active {
                endBackgroundTask()
                return
            }
            log("后台时间耗尽，暂停下载并登记后台处理任务")
            status.state = .suspendedBySystem
            status.lastSuspendedNotice = "此前在后台时间耗尽已暂停，回到应用后已自动继续"
            let remainingGalleries = (model.downloads.currentGid == nil ? 0 : 1) + model.downloads.waitList.count
            let hasArchives = model.archiver.hasRunningTasksSnapshot || !status.importingArchiveGids.isEmpty
            let remaining = remainingGalleries + (hasArchives ? 1 : 0)
            model.downloads.backgroundTimeWillExpire()
            if remaining > 0 {
                DownloadNotifier.shared.notifyBackgroundSuspended(completed: status.batchCompleted,
                                                                  total: max(status.batchTotal, remaining))
            }
            schedule()
            Task { @MainActor in
                await model.archiver.backgroundTimeWillExpire()
                await DownloadNotifier.shared.flushPendingNotifications()
                endBackgroundTask()
            }
        }
        if backgroundTask != .invalid {
            limitedMonitor = watchBackgroundQueue(model) {
                Task { @MainActor in
                    await DownloadNotifier.shared.flushPendingNotifications()
                    cancelRecovery()
                    endBackgroundTask()
                }
            }
        }
    }

    static func willEnterForeground() {
        endBackgroundTask()
        finishProcessing?()
        cancelRecovery()
        if let model {
            log("回到前台：\(model.downloads.isSuspended ? "恢复暂停的下载" : "继续")")
            model.downloads.enterForeground()
            Task { await model.archiver.enterForeground() }
            DownloadNotifier.shared.handleAppDidBecomeActive()
            // 若后台期间任务曾被系统回收，回到前台后立即补交新的持续处理任务
            requestContinuedProcessing(reason: "foreground")
        }
    }

    private static func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        limitedMonitor?.cancel()
        limitedMonitor = nil
        DownloadNotifier.shared.setRecoveryProgress(nil)
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    static func schedule() {
        guard !recoveryScheduled else { return }
        let request = BGProcessingTaskRequest(identifier: taskIdentifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        do {
            try BGTaskScheduler.shared.submit(request)
            recoveryScheduled = true
            log("后台处理任务已登记")
        } catch {
            log("后台处理任务登记失败，错误码 \((error as NSError).code)")
        }
    }

    fileprivate static func cancelRecovery() {
        guard recoveryScheduled else { return }
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: taskIdentifier)
        recoveryScheduled = false
    }

    fileprivate static func continuedStarted(_ model: AppModel) {
        endBackgroundTask()
        finishProcessing?()
        if model.downloads.isSuspended {
            log("持续处理任务接管已暂停的队列")
            model.downloads.resumeSuspendedQueue()
        }
        Task { await model.archiver.enterForeground() }
    }

    /// 没有实时活动时，用同一条静默通知跟踪有限后台时间和系统批准的后台续传。
    private static func watchBackgroundQueue(_ model: AppModel, onIdle: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        Task { @MainActor in
            let downloads = model.downloads
            while !Task.isCancelled {
                let running = await hasActiveArchives(model)
                guard !Task.isCancelled else { return }
                if !downloads.hasActiveDownloads && !running {
                    onIdle()
                    return
                }
                if !isContinuedRunning, !downloads.isSuspended, UIApplication.shared.applicationState == .background {
                    let current = downloads.currentGid.flatMap { downloads.downloadInfo($0) }
                    let body = DownloadTaskProgress.recoveryDescription(
                        current: current, waiting: downloads.waitList.count, hasArchives: running)
                    DownloadNotifier.shared.setRecoveryProgress(body)
                }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private static func handle(_ task: BGProcessingTask) {
        recoveryScheduled = false
        guard let model else { task.setTaskCompleted(success: false); return }
        guard !isContinuedRunning, finishProcessing == nil, UIApplication.shared.applicationState != .active else {
            task.setTaskCompleted(success: true)
            return
        }
        endBackgroundTask()
        let downloads = model.downloads
        log("后台处理任务开始")
        var completed = false
        func finishOnce(success: Bool) {
            guard !completed else { return }
            completed = true
            finishProcessing = nil
            DownloadNotifier.shared.setRecoveryProgress(nil)
            task.setTaskCompleted(success: success)
        }
        downloads.enterBackground()
        downloads.resumeSuspendedQueue()
        Task { await model.archiver.enterForeground() }
        let watcher = watchBackgroundQueue(model) {
            Task { @MainActor in
                await DownloadNotifier.shared.flushPendingNotifications()
                log("后台处理任务完成")
                finishOnce(success: true)
            }
        }
        finishProcessing = {
            watcher.cancel()
            finishOnce(success: true)
        }
        task.expirationHandler = {
            Task { @MainActor in
                guard !completed else { return }
                watcher.cancel()
                log("后台处理任务到期")
                guard UIApplication.shared.applicationState != .active, !isContinuedRunning else {
                    finishOnce(success: true)
                    return
                }
                downloads.backgroundTimeWillExpire()
                schedule()
                await model.archiver.backgroundTimeWillExpire()
                await DownloadNotifier.shared.flushPendingNotifications()
                finishOnce(success: false)
            }
        }
    }

    static func log(_ message: String) {
        DownloadLog.write(message)
    }
}

/// 一次持续处理任务（iOS 26+）：覆盖从提交时起加入的全部下载（画廊与归档），全部完成后结束。
/// 每秒按真实页数 / 字节加权向系统汇报进度，并在锁屏与灵动岛展示队列进度、实时速率与预计剩余时间。
@available(iOS 26, *)
@MainActor
final class ContinuedDownloadSession {
    private(set) static var current: ContinuedDownloadSession?
    /// 已提交、尚未开始运行的任务
    private static var pendingIdentifier: String?
    static var hasPending: Bool { pendingIdentifier != nil }

    private static let unitsPerPage: Int64 = 10_000
    private static let defaultGalleryPages: Int64 = 30
    private static let archiveWeightUnits: Int64 = 50 * unitsPerPage

    private let task: BGContinuedProcessingTask
    private let model: AppModel
    private var reported = DownloadTaskProgress()
    private var gids: [Int64] = []
    private var gidSet: Set<Int64> = []
    private var galleryWeights: [Int64: Int64] = [:]
    /// 同一轮更换下载节点或让位时保留已实际观测到的进度，防止重复计入或倒退。
    private var galleryProgress: [Int64: Int64] = [:]
    private var archives: [Int64] = []
    private var archiveSet: Set<Int64> = []
    private var monitor: Task<Void, Never>?
    private var lastSubtitle = ""
    private var lastTitle = ""
    private var lastBackgroundLog = Date.distantPast
    private var lastCompletedItems = 0
    private var lastFailedItems = 0
    private var lastTotalItems = 0
    private var lastActiveArchiveCount = 0
    private var hasTicked = false

    private init(task: BGContinuedProcessingTask, model: AppModel) {
        self.task = task
        self.model = model
    }

    static func cancelPendingIfIdle(force: Bool = false) {
        guard let id = pendingIdentifier else { return }
        if force || current == nil {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: id)
            pendingIdentifier = nil
        }
    }

    static func submitIfNeeded(model: AppModel, hasArchives: Bool = false, reason: String) {
        guard current == nil, pendingIdentifier == nil,
              model.downloads.hasActiveDownloads || hasArchives else { return }
        guard UIApplication.shared.applicationState != .background else { return }
        // 每次提交使用新的标识（同一标识只能注册一次）
        let identifier = "\(BackgroundDownloads.continuedIdentifierPrefix).\(UUID().uuidString)"
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            MainActor.assumeIsolated {
                guard let task = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                start(task, model: model, identifier: identifier)
            }
        }
        guard registered else {
            BackgroundDownloads.markContinuedRegistrationFailed()
            BackgroundDownloads.log("持续处理任务：注册失败（Info.plist 未声明标识）")
            return
        }
        let initialArchives = hasArchives ? 1 : 0
        let remainingGalleries = (model.downloads.currentGid == nil ? 0 : 1) + model.downloads.waitList.count
        let totalCount = max(remainingGalleries + initialArchives, 1)
        let (title, subtitle) = describeInitial(model: model, totalCount: totalCount, hasArchives: hasArchives)
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: title, subtitle: subtitle)
        request.strategy = .queue
        do {
            try BGTaskScheduler.shared.submit(request)
            pendingIdentifier = identifier
            BackgroundDownloads.status.state = .continuedPending
            BackgroundDownloads.log("持续处理任务：已提交（\(reason)）")
        } catch {
            BackgroundDownloads.log("持续处理任务：提交失败（\(reason)），错误码 \((error as NSError).code)")
        }
    }

    private static func start(_ task: BGContinuedProcessingTask, model: AppModel, identifier: String) {
        guard pendingIdentifier == identifier, BackgroundDownloads.isContinuedEnabled else {
            // 取消申请后系统仍可能回调。这个申请已无工作，不能把它显示成当前下载失败。
            if pendingIdentifier == identifier { pendingIdentifier = nil }
            task.updateTitle("后台任务已取消", subtitle: "本次申请已撤销")
            task.setTaskCompleted(success: true)
            BackgroundDownloads.log("持续处理任务：已撤销的申请延迟到达")
            return
        }
        pendingIdentifier = nil
        guard current == nil else {
            task.setTaskCompleted(success: true)
            return
        }
        let session = ContinuedDownloadSession(task: task, model: model)
        current = session
        BackgroundDownloads.continuedStarted(model)
        BackgroundDownloads.status.state = .continuedRunning
        BackgroundDownloads.log("持续处理任务：开始运行")
        session.run()
    }

    private func run() {
        task.progress.totalUnitCount = DownloadTaskProgress.totalUnits
        task.expirationHandler = { [weak self] in
            DispatchQueue.main.async { self?.expire() }
        }
        monitor = Task { [weak self] in
            while let self, !Task.isCancelled {
                guard await self.tick() else {
                    self.finish()
                    return
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// 更新加权总进度与系统卡片文案；返回是否还有下载
    private func tick() async -> Bool {
        let dm = model.downloads
        let registered = await model.archiver.activeGids
        guard Self.current === self, !Task.isCancelled else { return false }
        let active = [dm.currentGid].compactMap { $0 } + dm.waitList
        for gid in active where gidSet.insert(gid).inserted { gids.append(gid) }
        let activeArchives = Set(registered).union(BackgroundDownloads.status.importingArchiveGids).sorted()
        for gid in activeArchives where archiveSet.insert(gid).inserted { archives.append(gid) }

        let activeSet = Set(active)
        var doneUnits: Int64 = 0
        var totalUnits: Int64 = 0
        var completedItems = 0
        var failedItems = 0

        for gid in gids {
            let info = dm.downloadInfo(gid)
            let pages: Int64
            if let info, info.total > 0 {
                pages = Int64(info.total)
            } else if let cached = galleryWeights[gid] {
                pages = max(cached / Self.unitsPerPage, 1)
            } else {
                pages = Self.defaultGalleryPages
            }
            let weight = max(pages, 1) * Self.unitsPerPage
            galleryWeights[gid] = weight
            totalUnits += weight

            if !activeSet.contains(gid) {
                // 已离开队列（完成、失败、暂停、删除）的计入已处理，避免进度条回退
                galleryProgress.removeValue(forKey: gid)
                doneUnits += weight
                if info?.state == DownloadInfo.stateFailed {
                    failedItems += 1
                } else {
                    completedItems += 1
                }
            } else {
                let finished = min(max(info?.finished ?? 0, 0), Int(pages))
                let partial = gid == dm.currentGid ? dm.partialPageProgress : 0
                let completed = Int64(finished) * Self.unitsPerPage
                let partialUnits = Int64(partial * Double(Self.unitsPerPage))
                let observed = min(completed + partialUnits, max(weight - 1, 0))
                let done = min(max(galleryProgress[gid] ?? 0, observed), weight)
                galleryProgress[gid] = done
                doneUnits += done
            }
        }

        let activeArchiveSet = Set(activeArchives)
        var archiveProgresses: [(gid: Int64, progress: ArchiverProgress?, importing: Bool)] = []
        for gid in archives {
            let weight = Self.archiveWeightUnits
            totalUnits += weight
            if !activeArchiveSet.contains(gid) {
                doneUnits += weight
                if DownloadNotifier.shared.failedArchiveErrors[gid] != nil {
                    failedItems += 1
                } else {
                    completedItems += 1
                }
                continue
            }
            let p = await model.archiver.progress(gid: gid)
            let importing = BackgroundDownloads.status.importingArchiveGids.contains(gid)
            archiveProgresses.append((gid, p, importing))
            if importing {
                doneUnits += weight * 95 / 100
            } else if let p, p.total > 0 {
                doneUnits += weight * min(p.downloaded, p.total) / p.total
            }
        }

        // 等待归档状态时任务可能已到期。旧任务不得覆盖新任务或暂停提示。
        guard Self.current === self, !Task.isCancelled else { return false }
        reported.update(processed: doneUnits, total: totalUnits)
        if task.progress.completedUnitCount != reported.completedUnits {
            task.progress.completedUnitCount = reported.completedUnits
        }

        let totalItems = gids.count + archives.count
        lastTotalItems = totalItems
        lastCompletedItems = completedItems
        lastFailedItems = failedItems
        lastActiveArchiveCount = archiveProgresses.filter { $0.importing || $0.progress?.paused != true }.count
        hasTicked = true

        // 同步到全局可观察状态，供应用内“下载”页总览卡复用
        let st = BackgroundDownloads.status
        st.state = .continuedRunning
        st.batchTotal = totalItems
        st.batchCompleted = completedItems
        st.batchFailed = failedItems
        st.overallFraction = reported.fraction

        let currentIndex = min(completedItems + failedItems + 1, max(totalItems, 1))
        let (title, subtitle) = Self.describe(
            model: model,
            currentIndex: currentIndex,
            totalItems: totalItems,
            failedItems: failedItems,
            archiveProgresses: archiveProgresses
        )
        if title != lastTitle || subtitle != lastSubtitle {
            task.updateTitle(title, subtitle: subtitle)
            lastTitle = title
            lastSubtitle = subtitle
        }
        if UIApplication.shared.applicationState == .background, Date().timeIntervalSince(lastBackgroundLog) >= 30 {
            lastBackgroundLog = Date()
            let queuePercent = Int((reported.fraction * 100).rounded())
            let systemPercent = Int((task.progress.fractionCompleted * 100).rounded())
            BackgroundDownloads.log("后台下载中：\(title)，本次接收 \(dm.receivedBytes) B，队列 \(queuePercent)%，系统 \(systemPercent)%")
        }
        return dm.hasActiveDownloads || lastActiveArchiveCount > 0 || !st.importingArchiveGids.isEmpty
    }

    /// 首次提交任务时的初始文案
    private static func describeInitial(model: AppModel, totalCount: Int, hasArchives: Bool) -> (String, String) {
        let hideTitles = BackgroundDownloads.shouldHideTitlesOnLockScreen(model: model)
        if let gid = model.downloads.currentGid, let info = model.downloads.downloadInfo(gid) {
            let head = totalCount > 1 ? "下载中 (1/\(totalCount))" : "下载中"
            let progress = info.total > 0 ? "\(info.finished)/\(info.total) 页" : nil
            let title = [head, progress].compactMap { $0 }.joined(separator: " · ")
            let subtitle = hideTitles ? (totalCount > 1 ? "第 1/\(totalCount) 个画廊" : "后台下载进行中") : model.title(of: info.galleryInfo)
            return (title, subtitle)
        }
        if hasArchives {
            return (totalCount > 1 ? "归档下载 (1/\(totalCount))" : "归档下载", hideTitles ? "归档任务进行中" : "正在准备归档下载…")
        }
        return (totalCount > 1 ? "准备下载 (\(totalCount) 项)" : "准备下载", "正在初始化下载队列…")
    }

    /// 锁屏 / 灵动岛系统卡片文案：关键指标前置，避免长标题把页码/速率截断；隐私模式下隐去画廊标题
    private static func describe(
        model: AppModel,
        currentIndex: Int,
        totalItems: Int,
        failedItems: Int,
        archiveProgresses: [(gid: Int64, progress: ArchiverProgress?, importing: Bool)]
    ) -> (String, String) {
        let dm = model.downloads
        let hideTitles = BackgroundDownloads.shouldHideTitlesOnLockScreen(model: model)
        let counts = DownloadNotifier.shared.batchProgressCounts ?? (failedItems > 0 ? "\(failedItems) 项失败" : nil)

        // 1. 正在下载画廊
        if let gid = dm.currentGid, let info = dm.downloadInfo(gid) {
            let head = totalItems > 1 ? "下载中 (\(currentIndex)/\(totalItems))" : "下载中"
            let pagePart = info.total > 0 ? "\(info.finished)/\(info.total) 页" : "准备中"
            let speedPart = info.speed > 0 ? DownloadDisplay.speedText(info.speed) : nil
            let title = [head, pagePart, speedPart].compactMap { $0 }.joined(separator: " · ")

            let etaPart = DownloadDisplay.remainingText(info.remaining)
            var subParts = [counts, etaPart].compactMap { $0 }
            if hideTitles {
                if subParts.isEmpty {
                    subParts.append(totalItems > 1 ? "第 \(currentIndex)/\(totalItems) 个画廊" : "画廊下载中")
                }
            } else {
                subParts.append(model.title(of: info.galleryInfo))
            }
            return (title, subParts.joined(separator: " · "))
        }

        // 2. 正在下载 / 解压归档
        if let activeArchive = archiveProgresses.first(where: { $0.importing || !($0.progress?.paused ?? false) })
            ?? archiveProgresses.first {
            let archiveName = BackgroundDownloads.archiveTitle(for: activeArchive.gid, model: model)
            if activeArchive.importing {
                let title = totalItems > 1 ? "归档导入 (\(currentIndex)/\(totalItems))" : "归档导入中"
                let sub = hideTitles ? "正在解压并导入本地…" : "正在解压导入 · \(archiveName)"
                return (title, [counts, sub].compactMap { $0 }.joined(separator: " · "))
            }
            if let p = activeArchive.progress {
                let head = totalItems > 1 ? "归档下载 (\(currentIndex)/\(totalItems))" : "归档下载"
                let sizePart = p.total > 0
                    ? "\(DownloadDisplay.byteText(p.downloaded))/\(DownloadDisplay.byteText(p.total))"
                    : DownloadDisplay.byteText(p.downloaded)
                let speedPart = p.paused ? "已暂停" : (p.speed > 0 ? DownloadDisplay.speedText(p.speed) : nil)
                let title = [head, sizePart, speedPart].compactMap { $0 }.joined(separator: " · ")

                let etaPart = p.paused ? nil : DownloadDisplay.remainingText(p.remaining)
                var subParts = [counts, etaPart].compactMap { $0 }
                if hideTitles {
                    if subParts.isEmpty { subParts.append(p.paused ? "归档任务已暂停" : "归档下载中") }
                } else {
                    subParts.append(archiveName)
                }
                return (title, subParts.joined(separator: " · "))
            }
            let title = totalItems > 1 ? "归档下载 (\(currentIndex)/\(totalItems))" : "归档下载"
            let sub = hideTitles ? "正在连接服务器…" : archiveName
            return (title, [counts, sub].compactMap { $0 }.joined(separator: " · "))
        }

        // 3. 队列切换等待中
        let head = totalItems > 1 ? "等待下一项 (\(currentIndex)/\(totalItems))" : "等待下载"
        let sub = [counts, "正在准备下载队列…"].compactMap { $0 }.joined(separator: " · ")
        return (head, sub)
    }

    /// 系统要求结束（资源紧张、用户在系统界面中取消）
    private func expire() {
        guard Self.current === self else { return }
        monitor?.cancel()
        // 若到期瞬间所有画廊与归档任务实际已经结束，按完成收尾，避免误标失败或误发暂停通知
        if hasTicked,
           !model.downloads.hasActiveDownloads,
           lastActiveArchiveCount == 0,
           BackgroundDownloads.status.importingArchiveGids.isEmpty {
            BackgroundDownloads.log("持续处理任务：到期时队列已空闲，按完成收尾")
            finish()
            return
        }
        let inBackground = UIApplication.shared.applicationState == .background
        BackgroundDownloads.log("持续处理任务：被系统结束（\(inBackground ? "后台" : "前台")），\(lastTitle)，本次接收 \(model.downloads.receivedBytes) B")
        Self.current = nil
        if inBackground {
            task.updateTitle("后台下载已暂停", subtitle: "进度已保留，打开应用后继续")
            let st = BackgroundDownloads.status
            st.state = .suspendedBySystem
            st.lastSuspendedNotice = lastTotalItems > 0
                ? "上次在后台被系统暂停（已完成 \(lastCompletedItems)/\(lastTotalItems)），回到应用后已自动恢复"
                : "上次在后台被系统暂停，回到应用后已自动恢复"
            // 先标记队列暂挂，再发暂停通知，保证通知状态对账时序一致
            model.downloads.backgroundTimeWillExpire()
            DownloadNotifier.shared.notifyBackgroundSuspended(completed: lastCompletedItems, total: lastTotalItems)
            BackgroundDownloads.schedule()
            let task = self.task
            let model = self.model
            Task { @MainActor in
                await model.archiver.backgroundTimeWillExpire()
                await DownloadNotifier.shared.flushPendingNotifications()
                task.setTaskCompleted(success: false)
            }
        } else {
            task.updateTitle("后台任务已结束", subtitle: "下载在应用内继续")
            BackgroundDownloads.status.state = .idle
            task.setTaskCompleted(success: false)
        }
    }

    /// 队列空闲时立即收尾，不等待 monitor 下一次 1 秒唤醒
    func finishIfIdle() {
        guard Self.current === self,
              !model.downloads.hasActiveDownloads,
              !model.archiver.hasRunningTasksSnapshot,
              BackgroundDownloads.status.importingArchiveGids.isEmpty else { return }
        monitor?.cancel()
        finish()
    }

    private func finish() {
        guard Self.current === self else { return }
        Self.current = nil
        BackgroundDownloads.log("持续处理任务：下载全部结束")
        task.updateTitle("本轮下载已结束", subtitle: "可在下载页查看结果")
        task.progress.completedUnitCount = DownloadTaskProgress.totalUnits
        BackgroundDownloads.cancelRecovery()
        BackgroundDownloads.status.resetBatch()
        let task = self.task
        Task { @MainActor in
            await DownloadNotifier.shared.flushPendingNotifications()
            task.setTaskCompleted(success: true)
        }
    }

    /// 用户在设置中关闭
    func stop() {
        guard Self.current === self else { return }
        monitor?.cancel()
        BackgroundDownloads.log("持续处理任务：设置关闭")
        task.updateTitle("已关闭后台下载", subtitle: "下载在应用内继续")
        BackgroundDownloads.status.state = .continuedDisabled
        task.setTaskCompleted(success: true)
        Self.current = nil
    }
}
