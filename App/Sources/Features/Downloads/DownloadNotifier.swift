import Foundation
import Observation
import UIKit
import UserNotifications
import EhStorage
import EhSpider

/// 下载完成与失败通知。对应 Android `DownloadService` 的通知：
/// - 订阅 `DownloadManager.events`、`ArchiverDownloader.events` 并监听下载队列状态变更
/// - App 在前台时用 Toast，在后台时发本地通知（`UNUserNotificationCenter`）
/// - 首次有下载开始时请求通知权限；支持隐私模式隐藏标题、批次汇总与点击直达“下载”页
/// - 随任务真实状态自动更新或消除已投递通知：任务重试 / 完成 / 删除 / 重置 / 回前台后不再残留过期失败通知
///
/// 接入：在 App 启动时调用一次 `DownloadNotifier.shared.start(model)`（重复调用无副作用），
/// 确保冷启动点按通知也能正确路由到“下载”标签页，并在启动时清理历史残留的过期通知。
@MainActor
final class DownloadNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = DownloadNotifier()

    nonisolated private static let routeKey = "route"
    nonisolated private static let downloadsRoute = "downloads"
    nonisolated private static let threadID = "ehviewer.downloads"
    nonisolated private static let kindKey = "kind"
    nonisolated private static let gidKey = "gid"
    nonisolated private static let batchSucceededKey = "batchSucceeded"
    nonisolated private static let batchFailedGalleryGidsKey = "batchFailedGalleryGids"
    nonisolated private static let batchFailedArchiveGidsKey = "batchFailedArchiveGids"
    nonisolated private static let batchHasFailureKey = "batchHasFailure"
    nonisolated private static let silentUpdateKey = "silentUpdate"

    private struct ObservationSignature: Equatable {
        var failedGalleryGids: Set<Int64>
        var trackedGalleryStates: [Int64: Int]
        var isSuspended: Bool
        var hasActiveDownloads: Bool
        var totalCount: Int
    }

    private var started = false
    private var authorizationRequested = false
    private var tasks: [Task<Void, Never>] = []
    private weak var model: AppModel?

    /// 当前后台/连续批次的完成与失败 gid 集合（队列空闲后汇总并归零）
    private var batchSucceededGalleryGids: Set<Int64> = []
    private var batchFailedGalleryGids: Set<Int64> = []
    private var batchSucceededArchiveGids: Set<Int64> = []
    private var batchFailedArchiveGids: Set<Int64> = []

    /// 当前会话中尚未消除的归档失败原因（gid → 错误文案），供下载页与通知对账共享
    private(set) var failedArchiveErrors: [Int64: String] = [:]
    /// 自上次 509 后是否已重置额度或有页面/画廊成功下载
    private var quotaRecovered = false

    /// 通知中心中是否可能存在尚未清理的下载通知（冷启动默认 true，对账为空后置 false 避免无谓系统调用）
    private var mayHaveDeliveredNotifications = true
    /// 当前通知中心里已知关联的画廊 gid（用于快速判断状态变化是否影响通知）
    private var trackedGalleryGids: Set<Int64> = []
    private var lastObservedSignature: ObservationSignature?

    /// 串行执行通知投递与对账，防止 add / remove / deliveredNotifications 竞态
    private var notificationChain: Task<Void, Never>?
    private var postGeneration: UInt64 = 0
    private var reconcileScheduled = false
    private var reconcilePendingAnother = false

    private override init() {
        super.init()
    }

    func start(_ model: AppModel) {
        self.model = model
        UNUserNotificationCenter.current().delegate = self
        guard !started else { return }
        started = true
        let downloadEvents = model.downloads.events
        let archiverEvents = model.archiver.events
        tasks.append(Task { [weak self] in
            for await event in downloadEvents {
                self?.handle(event)
            }
        })
        tasks.append(Task { [weak self] in
            for await event in archiverEvents {
                self?.handle(event)
            }
        })
        observeDownloadStates()
        scheduleReconcile(force: true)
    }

    /// 在用户主动开始下载时调用（按 HIG：在需要时、有上下文地请求权限）
    func requestAuthorizationIfNeeded() {
        guard !authorizationRequested else { return }
        authorizationRequested = true
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            if settings.authorizationStatus == .notDetermined {
                _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
            }
        }
    }

    /// App 回到前台活跃态：消除“后台下载已暂停”并核对所有已投递通知
    func handleAppDidBecomeActive() {
        removeNotifications(ids: [DownloadNotificationReconciler.suspendedIdentifier])
        scheduleReconcile(force: true)
    }

    /// 开始或重试归档下载：清理旧归档失败状态与通知
    func archiveDidStart(gid: Int64) {
        failedArchiveErrors.removeValue(forKey: gid)
        batchFailedArchiveGids.remove(gid)
        removeNotifications(ids: [DownloadNotificationReconciler.archiveIdentifier(for: gid)])
        scheduleReconcile()
    }

    /// 用户在下载页移除了归档失败提示行
    func archiveFailureDismissed(gid: Int64) {
        failedArchiveErrors.removeValue(forKey: gid)
        batchFailedArchiveGids.remove(gid)
        removeNotifications(ids: [DownloadNotificationReconciler.archiveIdentifier(for: gid)])
        scheduleReconcile()
    }

    /// 用户在“我的”中重置图片额度成功：消除 509 通知
    func quotaDidReset() {
        quotaRecovered = true
        removeNotifications(ids: [DownloadNotificationReconciler.quota509Identifier])
        scheduleReconcile()
    }

    /// 后台持续任务被系统资源回收或后台时间耗尽时，提醒用户下载已暂挂
    func notifyBackgroundSuspended(completed: Int, total: Int) {
        guard !isActive else { return }
        let body: String
        if total > 0 {
            body = "已完成 \(completed)/\(total)，打开应用后将自动继续下载。"
        } else {
            body = "打开应用后将自动继续下载。"
        }
        post(
            id: DownloadNotificationReconciler.suspendedIdentifier,
            kind: .suspended,
            title: "后台下载已暂停",
            body: body
        )
    }

    /// 触发一次异步防抖对账：根据真实任务状态移除过期通知或静默更新批次汇总
    func scheduleReconcile(force: Bool = false) {
        if force { mayHaveDeliveredNotifications = true }
        guard mayHaveDeliveredNotifications, model != nil else { return }
        if reconcileScheduled {
            reconcilePendingAnother = true
            return
        }
        reconcileScheduled = true
        enqueueNotificationOp { [weak self] in
            // 短暂让出主线程以合并“全部开始 / 批量删除”等连续状态变更
            try? await Task.sleep(for: .milliseconds(50))
            while let self {
                self.reconcilePendingAnother = false
                await self.performReconcile()
                if !self.reconcilePendingAnother {
                    self.reconcileScheduled = false
                    break
                }
            }
        }
    }

    // MARK: 内部状态监听

    private var isActive: Bool {
        UIApplication.shared.applicationState == .active
    }

    private func title(_ info: DownloadInfo) -> String {
        model?.title(of: info.galleryInfo) ?? (info.title ?? "画廊 \(info.gid)")
    }

    private func observeDownloadStates() {
        guard let model else { return }
        withObservationTracking {
            _ = model.downloads.infos
            _ = model.downloads.isSuspended
            _ = model.downloads.currentGid
            _ = model.downloads.waitList
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.onDownloadStateChanged()
                self.observeDownloadStates()
            }
        }
    }

    private func onDownloadStateChanged() {
        guard mayHaveDeliveredNotifications, let model else { return }
        let signature = makeObservationSignature(downloads: model.downloads)
        guard signature != lastObservedSignature else { return }
        lastObservedSignature = signature
        scheduleReconcile()
    }

    private func makeObservationSignature(downloads: DownloadManager) -> ObservationSignature {
        var failed: Set<Int64> = []
        for (gid, info) in downloads.infos where info.state == DownloadInfo.stateFailed {
            failed.insert(gid)
        }
        var trackedStates: [Int64: Int] = [:]
        trackedStates.reserveCapacity(trackedGalleryGids.count)
        for gid in trackedGalleryGids {
            if let state = downloads.infos[gid]?.state {
                trackedStates[gid] = state
            }
        }
        return ObservationSignature(
            failedGalleryGids: failed,
            trackedGalleryStates: trackedStates,
            isSuspended: downloads.isSuspended,
            hasActiveDownloads: downloads.hasActiveDownloads,
            totalCount: downloads.infos.count
        )
    }

    // MARK: 事件处理

    private func handle(_ event: DownloadEvent) {
        guard let model else { return }
        switch event {
        case let .started(info):
            batchFailedGalleryGids.remove(info.gid)
            removeNotifications(ids: [DownloadNotificationReconciler.galleryIdentifier(for: info.gid)])
            scheduleReconcile()

        case .pageFinished:
            if !quotaRecovered {
                quotaRecovered = true
                removeNotifications(ids: [DownloadNotificationReconciler.quota509Identifier])
            }
            if model.downloads.isIdle {
                checkBatchFinished(model: model, silentIfEmpty: true)
            }

        case let .finished(info):
            let ok = info.state == DownloadInfo.stateFinish
            let galleryNotifID = DownloadNotificationReconciler.galleryIdentifier(for: info.gid)
            let archiveNotifID = DownloadNotificationReconciler.archiveIdentifier(for: info.gid)
            if ok {
                quotaRecovered = true
                batchFailedGalleryGids.remove(info.gid)
                batchSucceededGalleryGids.insert(info.gid)
                failedArchiveErrors.removeValue(forKey: info.gid)
                batchFailedArchiveGids.remove(info.gid)
                removeNotifications(ids: [DownloadNotificationReconciler.quota509Identifier, archiveNotifID])
                model.syncSidecarMetadata(for: [info.gid])
                model.downloadTags.refresh(model)
            } else {
                batchSucceededGalleryGids.remove(info.gid)
                batchFailedGalleryGids.insert(info.gid)
            }
            // 下载完成或部分完成后即持久化画廊封面 .thumb（优先命中本地缓存，不额外耗流）
            model.syncDownloadThumbnails(for: [info.gid])

            if isActive {
                // 前台已有 Toast 与列表反馈：移除可能残留的旧后台失败/完成通知
                removeNotifications(ids: [galleryNotifID])
                let body = ok ? "下载完成：\(title(info))" : "下载失败：\(title(info))（\(info.legacy) 页未完成）"
                if ok {
                    model.toast.show(body, systemImage: "checkmark.circle")
                } else {
                    model.toast.showError(body)
                }
            } else {
                let hideTitles = BackgroundDownloads.shouldHideTitlesOnLockScreen(model: model)
                if ok {
                    let pageTag = info.total > 0 ? "（\(info.total) 页）" : ""
                    let notifTitle = hideTitles ? "下载完成" : "下载完成\(pageTag)"
                    let notifBody = hideTitles ? "1 个画廊已下载完成\(pageTag)" : title(info)
                    post(id: galleryNotifID, kind: .galleryFinished, gid: info.gid, title: notifTitle, body: notifBody)
                } else {
                    let legacyTag = info.legacy > 0 ? "（剩余 \(info.legacy) 页未完成）" : ""
                    let notifBody = hideTitles ? "1 个画廊下载失败\(legacyTag)" : "\(title(info))\(legacyTag)"
                    post(id: galleryNotifID, kind: .galleryFailed, gid: info.gid, title: "下载失败", body: notifBody)
                }
            }

            scheduleReconcile()
            if model.downloads.isIdle {
                checkBatchFinished(model: model)
            }

        case .got509:
            quotaRecovered = false
            if isActive {
                model.toast.showError("图片配额已用尽（509），可在“我的”中重置额度")
            } else {
                post(
                    id: DownloadNotificationReconciler.quota509Identifier,
                    kind: .quota509,
                    title: "图片配额已用尽",
                    body: "下载遇到 509 错误，请在“我的”中重置额度后重试。"
                )
            }

        case .progress:
            if model.downloads.isIdle {
                checkBatchFinished(model: model, silentIfEmpty: true)
            }

        case .cancelled:
            scheduleReconcile()
            if model.downloads.isIdle {
                checkBatchFinished(model: model, silentIfEmpty: true)
            }
        }
    }

    private func handle(_ event: ArchiverEvent) {
        switch event {
        case let .progress(p):
            if failedArchiveErrors.removeValue(forKey: p.gid) != nil {
                batchFailedArchiveGids.remove(p.gid)
                removeNotifications(ids: [DownloadNotificationReconciler.archiveIdentifier(for: p.gid)])
                scheduleReconcile()
            }

        case let .success(gid, _, _):
            BackgroundDownloads.setArchiveImporting(gid, importing: true)
            failedArchiveErrors.removeValue(forKey: gid)

        case let .imported(gid, _):
            BackgroundDownloads.setArchiveImporting(gid, importing: false)
            failedArchiveErrors.removeValue(forKey: gid)
            batchFailedArchiveGids.remove(gid)
            batchSucceededArchiveGids.insert(gid)
            batchFailedGalleryGids.remove(gid)
            let archiveNotifID = DownloadNotificationReconciler.archiveIdentifier(for: gid)
            let galleryNotifID = DownloadNotificationReconciler.galleryIdentifier(for: gid)
            removeNotifications(ids: [galleryNotifID])
            guard let model else { return }
            model.syncSidecarMetadata(for: [gid])
            model.syncDownloadThumbnails(for: [gid])
            model.downloadTags.refresh(model)
            let name = BackgroundDownloads.archiveTitle(for: gid, model: model)
            if isActive {
                removeNotifications(ids: [archiveNotifID])
                model.toast.show("归档已导入：\(name)", systemImage: "archivebox")
            } else {
                let hideTitles = BackgroundDownloads.shouldHideTitlesOnLockScreen(model: model)
                post(
                    id: archiveNotifID,
                    kind: .archiveFinished,
                    gid: gid,
                    title: "归档下载完成",
                    body: hideTitles ? "1 个归档已解压并导入下载列表" : name
                )
            }
            scheduleReconcile()
            checkBatchFinished(model: model)

        case let .failure(gid, _, error):
            BackgroundDownloads.setArchiveImporting(gid, importing: false)
            failedArchiveErrors[gid] = error
            batchSucceededArchiveGids.remove(gid)
            batchFailedArchiveGids.insert(gid)
            guard let model else { return }
            let archiveNotifID = DownloadNotificationReconciler.archiveIdentifier(for: gid)
            if isActive {
                removeNotifications(ids: [archiveNotifID])
                model.toast.showError("归档下载失败：\(error)")
            } else {
                let hideTitles = BackgroundDownloads.shouldHideTitlesOnLockScreen(model: model)
                let name = BackgroundDownloads.archiveTitle(for: gid, model: model)
                post(
                    id: archiveNotifID,
                    kind: .archiveFailed,
                    gid: gid,
                    title: "归档下载失败",
                    body: hideTitles ? error : "\(name)：\(error)"
                )
            }
            scheduleReconcile()
            checkBatchFinished(model: model)

        case let .cancelled(gid, _):
            BackgroundDownloads.setArchiveImporting(gid, importing: false)
            failedArchiveErrors.removeValue(forKey: gid)
            batchFailedArchiveGids.remove(gid)
            removeNotifications(ids: [DownloadNotificationReconciler.archiveIdentifier(for: gid)])
            scheduleReconcile()
            if let model { checkBatchFinished(model: model, silentIfEmpty: true) }
        }
    }

    private func checkBatchFinished(model: AppModel, silentIfEmpty: Bool = false) {
        Task { @MainActor in
            let hasArchives = !(await model.archiver.activeGids).isEmpty
            guard model.downloads.isIdle, !hasArchives else { return }
            let succeeded = batchSucceededGalleryGids.union(batchSucceededArchiveGids).count
            let failedGalleries = batchFailedGalleryGids.sorted()
            let failedArchives = batchFailedArchiveGids.sorted()
            let failed = batchFailedGalleryGids.union(batchFailedArchiveGids).count
            batchSucceededGalleryGids.removeAll()
            batchFailedGalleryGids.removeAll()
            batchSucceededArchiveGids.removeAll()
            batchFailedArchiveGids.removeAll()
            // 仅在后台且本轮包含多项任务时发汇总通知，避免单本下载连发两条重复通知
            guard !silentIfEmpty, !isActive, succeeded + failed > 1 else {
                scheduleReconcile()
                return
            }
            let (title, body) = DownloadNotificationReconciler.batchSummaryContent(succeeded: succeeded, failed: failed)
            postBatchSummary(
                identifier: DownloadNotificationReconciler.batchSummaryIdentifier,
                title: title,
                body: body,
                succeededCount: succeeded,
                failedGalleryGids: failedGalleries,
                failedArchiveGids: failedArchives,
                silent: false
            )
        }
    }

    // MARK: 通知中心操作与对账

    private func enqueueNotificationOp(_ op: @escaping @MainActor () async -> Void) {
        let previous = notificationChain
        notificationChain = Task { @MainActor in
            await previous?.value
            await op()
        }
    }

    private func removeNotifications(ids: [String]) {
        guard !ids.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: ids)
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }

    private func post(
        id: String,
        kind: DownloadNotificationKind,
        gid: Int64? = nil,
        title: String,
        body: String
    ) {
        mayHaveDeliveredNotifications = true
        if let gid { trackedGalleryGids.insert(gid) }
        var userInfo: [AnyHashable: Any] = [
            Self.routeKey: Self.downloadsRoute,
            Self.kindKey: kind.rawValue,
        ]
        if let gid { userInfo[Self.gidKey] = NSNumber(value: gid) }
        addRequest(id: id, title: title, body: body, userInfo: userInfo, silent: false)
    }

    private func postBatchSummary(
        identifier: String,
        title: String,
        body: String,
        succeededCount: Int,
        failedGalleryGids: [Int64],
        failedArchiveGids: [Int64],
        silent: Bool
    ) {
        mayHaveDeliveredNotifications = true
        trackedGalleryGids.formUnion(failedGalleryGids)
        let hasFailure = !failedGalleryGids.isEmpty || !failedArchiveGids.isEmpty
        var userInfo: [AnyHashable: Any] = [
            Self.routeKey: Self.downloadsRoute,
            Self.kindKey: DownloadNotificationKind.batchSummary.rawValue,
            Self.batchSucceededKey: NSNumber(value: succeededCount),
            Self.batchFailedGalleryGidsKey: failedGalleryGids.map { NSNumber(value: $0) },
            Self.batchFailedArchiveGidsKey: failedArchiveGids.map { NSNumber(value: $0) },
            Self.batchHasFailureKey: NSNumber(value: hasFailure),
        ]
        if silent { userInfo[Self.silentUpdateKey] = NSNumber(value: true) }
        addRequest(id: identifier, title: title, body: body, userInfo: userInfo, silent: silent)
    }

    private func addRequest(
        id: String,
        title: String,
        body: String,
        userInfo: [AnyHashable: Any],
        silent: Bool
    ) {
        postGeneration &+= 1
        mayHaveDeliveredNotifications = true
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = silent ? nil : .default
        if silent { content.interruptionLevel = .passive }
        content.threadIdentifier = Self.threadID
        content.userInfo = userInfo
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        enqueueNotificationOp {
            try? await UNUserNotificationCenter.current().add(request)
        }
    }

    private func performReconcile() async {
        guard let model else { return }
        let startGeneration = postGeneration
        let center = UNUserNotificationCenter.current()
        let rawDelivered = await center.deliveredNotifications()
        let parsed = rawDelivered.compactMap(Self.parseDelivered)

        // 若通知中心里已经没有任何本 App 的下载通知（且期间没有新投递排队），暂停后续多余对账
        guard !parsed.isEmpty else {
            if postGeneration == startGeneration {
                trackedGalleryGids.removeAll()
                lastObservedSignature = nil
                mayHaveDeliveredNotifications = false
            }
            return
        }

        let activeArchives = Set(await model.archiver.activeGids)
        var galleryStates: [Int64: Int] = [:]
        galleryStates.reserveCapacity(model.downloads.infos.count)
        for (gid, info) in model.downloads.infos {
            galleryStates[gid] = info.state
        }

        // 顺手清理已完成或已重新开始的会话归档失败记录
        for gid in Array(failedArchiveErrors.keys) {
            if activeArchives.contains(gid) || galleryStates[gid] == DownloadInfo.stateFinish {
                failedArchiveErrors.removeValue(forKey: gid)
            }
        }

        let snapshot = DownloadNotificationSnapshot(
            galleryStates: galleryStates,
            activeArchiveGids: activeArchives,
            visibleFailedArchiveGids: Set(failedArchiveErrors.keys),
            isSuspended: model.downloads.isSuspended,
            hasActiveDownloads: model.downloads.hasActiveDownloads || !activeArchives.isEmpty,
            isAppActive: isActive,
            quotaRecovered: quotaRecovered
        )

        let plan = DownloadNotificationReconciler.reconcile(delivered: parsed, snapshot: snapshot)

        if !plan.removeIdentifiers.isEmpty {
            removeNotifications(ids: plan.removeIdentifiers)
        }

        if let update = plan.batchSummaryUpdate {
            let content = UNMutableNotificationContent()
            content.title = update.title
            content.body = update.body
            content.sound = nil
            content.interruptionLevel = .passive
            content.threadIdentifier = Self.threadID
            content.userInfo = [
                Self.routeKey: Self.downloadsRoute,
                Self.kindKey: DownloadNotificationKind.batchSummary.rawValue,
                Self.batchSucceededKey: NSNumber(value: update.succeededCount),
                Self.batchFailedGalleryGidsKey: update.failedGalleryGids.map { NSNumber(value: $0) },
                Self.batchFailedArchiveGidsKey: update.failedArchiveGids.map { NSNumber(value: $0) },
                Self.batchHasFailureKey: NSNumber(value: true),
                Self.silentUpdateKey: NSNumber(value: true),
            ]
            let request = UNNotificationRequest(identifier: update.identifier, content: content, trigger: nil)
            try? await center.add(request)
        }

        let removedSet = Set(plan.removeIdentifiers)
        let remaining = parsed.filter { !removedSet.contains($0.identifier) }
        var nextTracked: Set<Int64> = []
        for item in remaining {
            if let gid = item.gid { nextTracked.insert(gid) }
            if item.identifier == plan.batchSummaryUpdate?.identifier, let update = plan.batchSummaryUpdate {
                nextTracked.formUnion(update.failedGalleryGids)
            } else {
                nextTracked.formUnion(item.batchFailedGalleryGids)
            }
        }
        if postGeneration == startGeneration {
            trackedGalleryGids = nextTracked
            mayHaveDeliveredNotifications = !remaining.isEmpty || plan.batchSummaryUpdate != nil
            lastObservedSignature = mayHaveDeliveredNotifications
                ? makeObservationSignature(downloads: model.downloads)
                : nil
        } else {
            trackedGalleryGids.formUnion(nextTracked)
            mayHaveDeliveredNotifications = true
        }
    }

    private static func parseDelivered(_ notification: UNNotification) -> DeliveredDownloadNotification? {
        let req = notification.request
        let content = req.content
        let info = content.userInfo

        let kind: DownloadNotificationKind
        let gid: Int64?
        let batchHasFailure: Bool

        if let rawKind = info[kindKey] as? String,
           let parsedKind = DownloadNotificationKind(rawValue: rawKind) {
            kind = parsedKind
            gid = decodeInt64(info[gidKey])
            batchHasFailure = decodeBool(info[batchHasFailureKey])
                ?? (parsedKind == .batchSummary && (content.title == "全部下载已结束" || content.body.contains("失败")))
        } else if let inferred = DownloadNotificationReconciler.infer(
            identifier: req.identifier,
            title: content.title,
            body: content.body
        ) {
            kind = inferred.kind
            gid = inferred.gid
            batchHasFailure = inferred.batchHasFailure
        } else {
            return nil
        }

        return DeliveredDownloadNotification(
            identifier: req.identifier,
            kind: kind,
            gid: gid,
            title: content.title,
            body: content.body,
            batchSucceededCount: decodeInt(info[batchSucceededKey]) ?? 0,
            batchFailedGalleryGids: decodeGids(info[batchFailedGalleryGidsKey]),
            batchFailedArchiveGids: decodeGids(info[batchFailedArchiveGidsKey]),
            batchHasFailure: batchHasFailure
        )
    }

    private static func decodeInt64(_ value: Any?) -> Int64? {
        if let v = value as? Int64 { return v }
        if let v = value as? Int { return Int64(v) }
        if let n = value as? NSNumber { return n.int64Value }
        return nil
    }

    private static func decodeInt(_ value: Any?) -> Int? {
        if let v = value as? Int { return v }
        if let n = value as? NSNumber { return n.intValue }
        return nil
    }

    private static func decodeBool(_ value: Any?) -> Bool? {
        if let v = value as? Bool { return v }
        if let n = value as? NSNumber { return n.boolValue }
        return nil
    }

    private static func decodeGids(_ value: Any?) -> [Int64] {
        if let arr = value as? [Int64] { return arr }
        if let arr = value as? [Int] { return arr.map(Int64.init) }
        if let arr = value as? [NSNumber] { return arr.map(\.int64Value) }
        return []
    }

    // MARK: UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let userInfo = notification.request.content.userInfo
        let isSilentUpdate = (userInfo[DownloadNotifier.silentUpdateKey] as? Bool)
            ?? (userInfo[DownloadNotifier.silentUpdateKey] as? NSNumber)?.boolValue
            ?? false
        // 前台静默更新批次汇总时只更新通知列表，不弹横幅不响铃；其余前台通知已有应用内 Toast，不重复展示
        completionHandler(isSilentUpdate ? [.list] : [])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let route = response.notification.request.content.userInfo[DownloadNotifier.routeKey] as? String
        if route == DownloadNotifier.downloadsRoute {
            Task { @MainActor in
                DownloadNotifier.shared.model?.showDownloads()
                DownloadNotifier.shared.scheduleReconcile(force: true)
            }
        }
        completionHandler()
    }
}
