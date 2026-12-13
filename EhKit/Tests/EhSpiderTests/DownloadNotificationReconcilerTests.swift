import EhSpider
import EhStorage
import Foundation
import Testing

@Suite("DownloadNotificationReconciler")
struct DownloadNotificationReconcilerTests {

    @Test("连续下载期间不逐本提醒，最后只生成一条汇总")
    func oneSummaryPerQueue() throws {
        var batch = DownloadNotificationBatch()
        for gid in 1...15 {
            batch.record(.succeeded, for: Int64(gid))
            #expect(batch.finishIfIdle(hasActiveDownloads: true) == nil)
        }
        #expect(batch.progressBody("当前 4/44 页") == "已完成 15 项 · 当前 4/44 页")
        let summaryResult = batch.finishIfIdle(hasActiveDownloads: false)
        let summary = try #require(summaryResult)
        #expect(summary.identifier == "download-all")
        #expect(summary.body == "共完成 15 项任务")
        #expect(batch.finishIfIdle(hasActiveDownloads: false) == nil)
        #expect(batch.progressBody("正在处理归档") == "正在处理归档")
        batch.record(.succeeded, for: 16)
        let nextResult = batch.finishIfIdle(hasActiveDownloads: false)
        let next = try #require(nextResult)
        #expect(next.identifier == summary.identifier)
        #expect(next.succeededCount == 1)
    }

    @Test("普通下载与归档共用统计，失败后继续更新页数，重试成功只计一次")
    func mixedProgressAndRetry() throws {
        var batch = DownloadNotificationBatch()
        batch.record(.galleryFailed, for: 10)
        batch.record(.succeeded, for: 20)
        #expect(batch.progressBody("当前 1/44 页") == "已完成 1 项，失败 1 项 · 当前 1/44 页")
        #expect(batch.progressBody("当前 2/44 页") == "已完成 1 项，失败 1 项 · 当前 2/44 页")
        batch.record(nil, for: 10)
        #expect(batch.progressBody("正在处理归档") == "已完成 1 项 · 正在处理归档")
        batch.record(.succeeded, for: 10)
        batch.record(.succeeded, for: 10)
        batch.record(.galleryFailed, for: 30)
        batch.record(.archiveFailed, for: 40)
        batch.record(.archiveFailed, for: 50)
        batch.dismissArchiveFailure(for: 50)
        batch.dismissArchiveFailure(for: 30)
        let summaryResult = batch.finishIfIdle(hasActiveDownloads: false)
        let summary = try #require(summaryResult)
        #expect(summary.body == "成功 2 项，失败 2 项")
        #expect(summary.failedGalleryGids == [30])
        #expect(summary.failedArchiveGids == [40])
    }

    @Test("同一标识的进度和汇总按当前队列状态清理，下一轮移除旧版逐本通知")
    func progressAndSummaryShareIdentifier() {
        let id = DownloadNotificationReconciler.batchSummaryIdentifier
        let progress = DeliveredDownloadNotification(identifier: id, kind: .batchProgress, body: "已完成 1 项，失败 1 项")
        let summary = DeliveredDownloadNotification(identifier: id, kind: .batchSummary, batchSucceededCount: 1)
        let legacy = [
            DeliveredDownloadNotification(identifier: "download-1", kind: .galleryFinished, gid: 1),
            DeliveredDownloadNotification(identifier: "archive-2", kind: .archiveFinished, gid: 2),
        ]
        let states = [Int64(1): DownloadInfo.stateFinish, 2: DownloadInfo.stateFinish]
        var snapshot = DownloadNotificationSnapshot(galleryStates: states, hasActiveDownloads: true)
        func removals(_ items: [DeliveredDownloadNotification]) -> [String] {
            DownloadNotificationReconciler.reconcile(delivered: items, snapshot: snapshot).removeIdentifiers
        }
        #expect(removals([progress]).isEmpty)
        #expect(removals([summary] + legacy) == [id, "download-1", "archive-2"])
        snapshot.isAppActive = true
        #expect(removals([progress]) == [id])
        snapshot.isAppActive = false
        snapshot.isSuspended = true
        #expect(removals([progress]) == [id])
        snapshot.isSuspended = false
        snapshot.hasActiveDownloads = false
        #expect(removals([progress]) == [id])
        #expect(removals([summary]).isEmpty)
    }

    @Test("单画廊失败通知随任务状态变化保留或消除")
    func galleryFailedNotification() {
        let notif = DeliveredDownloadNotification(
            identifier: DownloadNotificationReconciler.galleryIdentifier(for: 101),
            kind: .galleryFailed,
            gid: 101,
            title: "下载失败",
            body: "画廊 A（剩余 3 页未完成）"
        )

        // 仍为失败态：保留
        let keepPlan = DownloadNotificationReconciler.reconcile(
            delivered: [notif],
            snapshot: DownloadNotificationSnapshot(galleryStates: [101: DownloadInfo.stateFailed])
        )
        #expect(keepPlan.isEmpty)

        // 已完成 / 正在下载 / 排队 / 已重置 / 已删除：全部应消除
        let resolvedStates: [[Int64: Int]] = [
            [101: DownloadInfo.stateFinish],
            [101: DownloadInfo.stateDownload],
            [101: DownloadInfo.stateWait],
            [101: DownloadInfo.stateNone],
            [:],
        ]
        for states in resolvedStates {
            let plan = DownloadNotificationReconciler.reconcile(
                delivered: [notif],
                snapshot: DownloadNotificationSnapshot(galleryStates: states)
            )
            #expect(plan.removeIdentifiers == ["download-101"])
            #expect(plan.batchSummaryUpdate == nil)
        }
    }

    @Test("单画廊完成通知在仍完成时保留，被重下或删除后消除")
    func galleryFinishedNotification() {
        let notif = DeliveredDownloadNotification(
            identifier: DownloadNotificationReconciler.galleryIdentifier(for: 202),
            kind: .galleryFinished,
            gid: 202,
            title: "下载完成",
            body: "画廊 B"
        )

        let keepPlan = DownloadNotificationReconciler.reconcile(
            delivered: [notif],
            snapshot: DownloadNotificationSnapshot(galleryStates: [202: DownloadInfo.stateFinish])
        )
        #expect(keepPlan.isEmpty)

        let deletedPlan = DownloadNotificationReconciler.reconcile(
            delivered: [notif],
            snapshot: DownloadNotificationSnapshot(galleryStates: [:])
        )
        #expect(deletedPlan.removeIdentifiers == ["download-202"])

        let redownloadPlan = DownloadNotificationReconciler.reconcile(
            delivered: [notif],
            snapshot: DownloadNotificationSnapshot(galleryStates: [202: DownloadInfo.stateWait])
        )
        #expect(redownloadPlan.removeIdentifiers == ["download-202"])
    }

    @Test("归档失败通知在重试、完成、改普通下载或冷启动消失后消除")
    func archiveFailedNotification() {
        let notif = DeliveredDownloadNotification(
            identifier: DownloadNotificationReconciler.archiveIdentifier(for: 303),
            kind: .archiveFailed,
            gid: 303,
            title: "归档下载失败",
            body: "画廊 C：HTTP 502"
        )

        // 当前会话中仍可见归档失败且未重试、未完成：保留
        let keepPlan = DownloadNotificationReconciler.reconcile(
            delivered: [notif],
            snapshot: DownloadNotificationSnapshot(visibleFailedArchiveGids: [303])
        )
        #expect(keepPlan.isEmpty)

        // 重新发起归档下载：消除
        let restartedPlan = DownloadNotificationReconciler.reconcile(
            delivered: [notif],
            snapshot: DownloadNotificationSnapshot(activeArchiveGids: [303], visibleFailedArchiveGids: [303])
        )
        #expect(restartedPlan.removeIdentifiers == ["archive-303"])

        // 已通过普通下载完成或正在普通下载：消除
        for state in [DownloadInfo.stateFinish, DownloadInfo.stateDownload, DownloadInfo.stateWait] {
            let plan = DownloadNotificationReconciler.reconcile(
                delivered: [notif],
                snapshot: DownloadNotificationSnapshot(galleryStates: [303: state], visibleFailedArchiveGids: [303])
            )
            #expect(plan.removeIdentifiers == ["archive-303"])
        }

        // 用户关闭错误提示或冷启动（界面不再有该失败归档）：消除
        let dismissedPlan = DownloadNotificationReconciler.reconcile(
            delivered: [notif],
            snapshot: DownloadNotificationSnapshot(visibleFailedArchiveGids: [])
        )
        #expect(dismissedPlan.removeIdentifiers == ["archive-303"])
    }

    @Test("批次失败汇总在部分失败项完成后静默更新，全部解决后消除")
    func batchSummaryPartialUpdateAndRemoval() throws {
        let initial = DeliveredDownloadNotification(
            identifier: DownloadNotificationReconciler.batchSummaryIdentifier,
            kind: .batchSummary,
            title: "全部下载已结束",
            body: "成功 1 项，失败 2 项",
            batchSucceededCount: 1,
            batchFailedGalleryGids: [10, 20],
            batchFailedArchiveGids: [],
            batchHasFailure: true
        )

        // 10 和 20 仍失败：不变
        let unchanged = DownloadNotificationReconciler.reconcile(
            delivered: [initial],
            snapshot: DownloadNotificationSnapshot(galleryStates: [
                1: DownloadInfo.stateFinish,
                10: DownloadInfo.stateFailed,
                20: DownloadInfo.stateFailed,
            ])
        )
        #expect(unchanged.isEmpty)

        // 10 已重下完成，20 仍失败：静默更新为“成功 2 项，失败 1 项”
        let partial = DownloadNotificationReconciler.reconcile(
            delivered: [initial],
            snapshot: DownloadNotificationSnapshot(galleryStates: [
                1: DownloadInfo.stateFinish,
                10: DownloadInfo.stateFinish,
                20: DownloadInfo.stateFailed,
            ])
        )
        #expect(partial.removeIdentifiers.isEmpty)
        let update = try #require(partial.batchSummaryUpdate)
        #expect(update.identifier == "download-all")
        #expect(update.title == "全部下载已结束")
        #expect(update.body == "成功 2 项，失败 1 项")
        #expect(update.succeededCount == 2)
        #expect(update.failedGalleryGids == [20])
        #expect(update.failedArchiveGids.isEmpty)

        // 更新后再次以相同快照对账：幂等不重复更新
        let updatedDelivered = DeliveredDownloadNotification(
            identifier: "download-all",
            kind: .batchSummary,
            title: update.title,
            body: update.body,
            batchSucceededCount: update.succeededCount,
            batchFailedGalleryGids: update.failedGalleryGids,
            batchFailedArchiveGids: update.failedArchiveGids,
            batchHasFailure: true
        )
        let idempotent = DownloadNotificationReconciler.reconcile(
            delivered: [updatedDelivered],
            snapshot: DownloadNotificationSnapshot(galleryStates: [
                1: DownloadInfo.stateFinish,
                10: DownloadInfo.stateFinish,
                20: DownloadInfo.stateFailed,
            ])
        )
        #expect(idempotent.isEmpty)

        // 20 也下完或删除：汇总通知彻底消除
        let finishedAll = DownloadNotificationReconciler.reconcile(
            delivered: [updatedDelivered],
            snapshot: DownloadNotificationSnapshot(galleryStates: [
                1: DownloadInfo.stateFinish,
                10: DownloadInfo.stateFinish,
                20: DownloadInfo.stateFinish,
            ])
        )
        #expect(finishedAll.removeIdentifiers == ["download-all"])
        #expect(finishedAll.batchSummaryUpdate == nil)
    }

    @Test("画廊与归档混合失败的批次汇总去重计数并在归档失败消除后更新")
    func batchSummaryMixedGalleryAndArchive() throws {
        let initial = DeliveredDownloadNotification(
            identifier: "download-all",
            kind: .batchSummary,
            title: "全部下载已结束",
            body: "2 项任务失败，打开应用可重试",
            batchSucceededCount: 0,
            batchFailedGalleryGids: [77],
            batchFailedArchiveGids: [77, 88],
            batchHasFailure: true
        )

        // 77 已下载完成（同时解决画廊和归档失败），88 的归档仍失败：成功应只 +1，剩余 1 项失败
        let plan = DownloadNotificationReconciler.reconcile(
            delivered: [initial],
            snapshot: DownloadNotificationSnapshot(
                galleryStates: [77: DownloadInfo.stateFinish],
                visibleFailedArchiveGids: [88]
            )
        )
        let update = try #require(plan.batchSummaryUpdate)
        #expect(update.succeededCount == 1)
        #expect(update.failedGalleryGids.isEmpty)
        #expect(update.failedArchiveGids == [88])
        #expect(update.body == "成功 1 项，失败 1 项")
    }

    @Test("全失败批次中部分开始重试时扣减失败数且不误增成功数")
    func batchSummaryAllFailedRetryInProgress() {
        let initial = DeliveredDownloadNotification(
            identifier: "download-all",
            kind: .batchSummary,
            title: "全部下载已结束",
            body: "2 项任务失败，打开应用可重试",
            batchSucceededCount: 0,
            batchFailedGalleryGids: [11, 12],
            batchFailedArchiveGids: [],
            batchHasFailure: true
        )

        let retryingOne = DownloadNotificationReconciler.reconcile(
            delivered: [initial],
            snapshot: DownloadNotificationSnapshot(galleryStates: [
                11: DownloadInfo.stateDownload,
                12: DownloadInfo.stateFailed,
            ])
        )
        #expect(retryingOne.removeIdentifiers.isEmpty)
        #expect(retryingOne.batchSummaryUpdate?.body == "1 项任务失败，打开应用可重试")
        #expect(retryingOne.batchSummaryUpdate?.succeededCount == 0)
        #expect(retryingOne.batchSummaryUpdate?.failedGalleryGids == [12])

        // 两个都开始重试：直接消除失败汇总通知
        let retryingBoth = DownloadNotificationReconciler.reconcile(
            delivered: [initial],
            snapshot: DownloadNotificationSnapshot(galleryStates: [
                11: DownloadInfo.stateDownload,
                12: DownloadInfo.stateWait,
            ])
        )
        #expect(retryingBoth.removeIdentifiers == ["download-all"])
        #expect(retryingBoth.batchSummaryUpdate == nil)
    }

    @Test("兼容旧版无 gid 列表的批次失败汇总通知")
    func legacyBatchSummaryNotification() {
        let legacy = DeliveredDownloadNotification(
            identifier: "download-all",
            kind: .batchSummary,
            title: "全部下载已结束",
            body: "1 项任务失败，打开应用可重试",
            batchHasFailure: true
        )

        // 全局仍有失败任务：保留
        let keepPlan = DownloadNotificationReconciler.reconcile(
            delivered: [legacy],
            snapshot: DownloadNotificationSnapshot(galleryStates: [99: DownloadInfo.stateFailed])
        )
        #expect(keepPlan.isEmpty)

        // 全局已经没有失败任务：消除
        let clearPlan = DownloadNotificationReconciler.reconcile(
            delivered: [legacy],
            snapshot: DownloadNotificationSnapshot(galleryStates: [99: DownloadInfo.stateFinish])
        )
        #expect(clearPlan.removeIdentifiers == ["download-all"])
    }

    @Test("后台暂停与 509 配额通知在恢复或回到前台后消除")
    func suspendedAndQuotaNotifications() {
        let suspended = DeliveredDownloadNotification(
            identifier: DownloadNotificationReconciler.suspendedIdentifier,
            kind: .suspended,
            title: "后台下载已暂停",
            body: "已完成 1/3，打开应用后将自动继续下载。"
        )
        let quota = DeliveredDownloadNotification(
            identifier: DownloadNotificationReconciler.quota509Identifier,
            kind: .quota509,
            title: "图片配额已用尽",
            body: "下载遇到 509 错误，请在“我的”中重置额度后重试。"
        )

        // 后台暂挂且有失败项、额度未恢复：两者均保留
        let keepPlan = DownloadNotificationReconciler.reconcile(
            delivered: [suspended, quota],
            snapshot: DownloadNotificationSnapshot(
                galleryStates: [50: DownloadInfo.stateFailed],
                isSuspended: true,
                hasActiveDownloads: true,
                isAppActive: false,
                quotaRecovered: false
            )
        )
        #expect(keepPlan.isEmpty)

        // 回到前台且未恢复额度、仍有失败项：消除 suspended，保留 quota
        let foregroundPlan = DownloadNotificationReconciler.reconcile(
            delivered: [suspended, quota],
            snapshot: DownloadNotificationSnapshot(
                galleryStates: [50: DownloadInfo.stateFailed],
                isSuspended: false,
                hasActiveDownloads: false,
                isAppActive: true,
                quotaRecovered: false
            )
        )
        #expect(foregroundPlan.removeIdentifiers == ["download-suspended"])

        // 额度已恢复（重置额度或有新页下完）：消除 quota
        let recoveredPlan = DownloadNotificationReconciler.reconcile(
            delivered: [quota],
            snapshot: DownloadNotificationSnapshot(
                galleryStates: [50: DownloadInfo.stateFailed],
                quotaRecovered: true
            )
        )
        #expect(recoveredPlan.removeIdentifiers == ["download-509"])

        // 无失败任务且队列空闲：也消除 quota
        let idleNoFailurePlan = DownloadNotificationReconciler.reconcile(
            delivered: [quota],
            snapshot: DownloadNotificationSnapshot(
                galleryStates: [50: DownloadInfo.stateFinish],
                hasActiveDownloads: false,
                quotaRecovered: false
            )
        )
        #expect(idleNoFailurePlan.removeIdentifiers == ["download-509"])
    }

    @Test("旧版通知标识与标题推断兼容")
    func inferLegacyNotificationMetadata() {
        let gFail = DownloadNotificationReconciler.infer(identifier: "download-12345", title: "下载失败", body: "xxx")
        #expect(gFail?.kind == .galleryFailed)
        #expect(gFail?.gid == 12345)

        let gDone = DownloadNotificationReconciler.infer(identifier: "download-12345", title: "下载完成（20 页）", body: "xxx")
        #expect(gDone?.kind == .galleryFinished)
        #expect(gDone?.gid == 12345)

        let aFail = DownloadNotificationReconciler.infer(identifier: "archive-678", title: "归档下载失败", body: "err")
        #expect(aFail?.kind == .archiveFailed)
        #expect(aFail?.gid == 678)

        let batchFail = DownloadNotificationReconciler.infer(identifier: "download-all", title: "全部下载已结束", body: "1 项任务失败，打开应用可重试")
        #expect(batchFail?.kind == .batchSummary)
        #expect(batchFail?.batchHasFailure == true)

        let batchOk = DownloadNotificationReconciler.infer(identifier: "download-all", title: "全部下载已完成", body: "共完成 3 项任务")
        #expect(batchOk?.kind == .batchSummary)
        #expect(batchOk?.batchHasFailure == false)

        #expect(DownloadNotificationReconciler.infer(identifier: "download-suspended", title: "后台下载已暂停", body: "")?.kind == .suspended)
        #expect(DownloadNotificationReconciler.infer(identifier: "download-509", title: "图片配额已用尽", body: "")?.kind == .quota509)
        #expect(DownloadNotificationReconciler.infer(identifier: "other-notification", title: "其他", body: "") == nil)
    }
}
