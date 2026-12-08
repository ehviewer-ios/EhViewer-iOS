import EhStorage
import Foundation

/// 本地下载通知分类（写入 `UNNotificationContent.userInfo`，也支持从旧版 identifier / title 推断）
public enum DownloadNotificationKind: String, Sendable, Hashable {
    case galleryFailed = "gallery_failed"
    case galleryFinished = "gallery_finished"
    case archiveFailed = "archive_failed"
    case archiveFinished = "archive_finished"
    case batchSummary = "batch_summary"
    case suspended = "suspended"
    case quota509 = "quota_509"
}

/// 通知中心中一条已投递的下载通知（纯值描述，与 UserNotifications 解耦便于单元测试）
public struct DeliveredDownloadNotification: Sendable, Hashable {
    public var identifier: String
    public var kind: DownloadNotificationKind
    public var gid: Int64?
    public var title: String
    public var body: String
    /// 仅 `.batchSummary` 使用：已记录的成功项数
    public var batchSucceededCount: Int
    /// 仅 `.batchSummary` 使用：尚未解决的失败画廊 gid 列表
    public var batchFailedGalleryGids: [Int64]
    /// 仅 `.batchSummary` 使用：尚未解决的失败归档 gid 列表
    public var batchFailedArchiveGids: [Int64]
    /// 仅 `.batchSummary` 使用：是否含失败文案（兼容旧版无 gid 列表的历史通知）
    public var batchHasFailure: Bool

    public init(
        identifier: String,
        kind: DownloadNotificationKind,
        gid: Int64? = nil,
        title: String = "",
        body: String = "",
        batchSucceededCount: Int = 0,
        batchFailedGalleryGids: [Int64] = [],
        batchFailedArchiveGids: [Int64] = [],
        batchHasFailure: Bool = false
    ) {
        self.identifier = identifier
        self.kind = kind
        self.gid = gid
        self.title = title
        self.body = body
        self.batchSucceededCount = batchSucceededCount
        self.batchFailedGalleryGids = batchFailedGalleryGids
        self.batchFailedArchiveGids = batchFailedArchiveGids
        self.batchHasFailure = batchHasFailure
    }
}

/// 当前下载与归档任务状态快照（供通知对账使用）
public struct DownloadNotificationSnapshot: Sendable, Hashable {
    /// 下载列表中各画廊当前状态（`DownloadInfo.state*`）
    public var galleryStates: [Int64: Int]
    /// 当前活跃（下载中 / 暂停 / 正在解压导入）的归档 gid
    public var activeArchiveGids: Set<Int64>
    /// 当前会话中仍可见、尚未消除的归档失败 gid（冷启动后为空）
    public var visibleFailedArchiveGids: Set<Int64>
    /// 队列是否因后台时间耗尽 / 系统资源回收而暂挂等待恢复
    public var isSuspended: Bool
    /// 是否有活跃下载（画廊或归档）
    public var hasActiveDownloads: Bool
    /// App 当前是否位于前台活跃状态
    public var isAppActive: Bool
    /// 自上次 509 后是否已重置额度或已有页面/画廊成功下载
    public var quotaRecovered: Bool

    public init(
        galleryStates: [Int64: Int] = [:],
        activeArchiveGids: Set<Int64> = [],
        visibleFailedArchiveGids: Set<Int64> = [],
        isSuspended: Bool = false,
        hasActiveDownloads: Bool = false,
        isAppActive: Bool = false,
        quotaRecovered: Bool = false
    ) {
        self.galleryStates = galleryStates
        self.activeArchiveGids = activeArchiveGids
        self.visibleFailedArchiveGids = visibleFailedArchiveGids
        self.isSuspended = isSuspended
        self.hasActiveDownloads = hasActiveDownloads
        self.isAppActive = isAppActive
        self.quotaRecovered = quotaRecovered
    }
}

/// 对账结果中需要静默更新的批次汇总通知
public struct BatchSummaryNotificationUpdate: Sendable, Hashable {
    public var identifier: String
    public var title: String
    public var body: String
    public var succeededCount: Int
    public var failedGalleryGids: [Int64]
    public var failedArchiveGids: [Int64]

    public init(
        identifier: String,
        title: String,
        body: String,
        succeededCount: Int,
        failedGalleryGids: [Int64],
        failedArchiveGids: [Int64]
    ) {
        self.identifier = identifier
        self.title = title
        self.body = body
        self.succeededCount = succeededCount
        self.failedGalleryGids = failedGalleryGids
        self.failedArchiveGids = failedArchiveGids
    }
}

/// 通知对账计划：列出需消除的过期通知以及需静默更新的汇总通知
public struct DownloadNotificationReconcilePlan: Sendable, Hashable {
    public var removeIdentifiers: [String]
    public var batchSummaryUpdate: BatchSummaryNotificationUpdate?

    public init(
        removeIdentifiers: [String] = [],
        batchSummaryUpdate: BatchSummaryNotificationUpdate? = nil
    ) {
        self.removeIdentifiers = removeIdentifiers
        self.batchSummaryUpdate = batchSummaryUpdate
    }

    public var isEmpty: Bool {
        removeIdentifiers.isEmpty && batchSummaryUpdate == nil
    }
}

/// 下载本地通知与任务状态对账器（纯逻辑，无系统通知依赖）。
///
/// 负责依据当前下载队列、归档状态与前后台状态，决定哪些已投递的失败 / 暂停 / 509 / 汇总通知
/// 已经过时应当消除，以及包含部分未解决失败项的批次汇总通知应如何静默更新。
public enum DownloadNotificationReconciler {
    public static let batchSummaryIdentifier = "download-all"
    public static let suspendedIdentifier = "download-suspended"
    public static let quota509Identifier = "download-509"
    public static let galleryPrefix = "download-"
    public static let archivePrefix = "archive-"

    public static func galleryIdentifier(for gid: Int64) -> String {
        "\(galleryPrefix)\(gid)"
    }

    public static func archiveIdentifier(for gid: Int64) -> String {
        "\(archivePrefix)\(gid)"
    }

    /// 统一生成批次汇总通知的标题与正文
    public static func batchSummaryContent(succeeded: Int, failed: Int) -> (title: String, body: String) {
        let title = failed == 0 ? "全部下载已完成" : "全部下载已结束"
        let body: String
        if failed == 0 {
            body = "共完成 \(succeeded) 项任务"
        } else if succeeded == 0 {
            body = "\(failed) 项任务失败，打开应用可重试"
        } else {
            body = "成功 \(succeeded) 项，失败 \(failed) 项"
        }
        return (title, body)
    }

    /// 兼容未写入 `kind` 元数据的旧版本已投递通知：根据 identifier 与标题/正文推断类型与 gid
    public static func infer(
        identifier: String,
        title: String,
        body: String
    ) -> (kind: DownloadNotificationKind, gid: Int64?, batchHasFailure: Bool)? {
        if identifier == batchSummaryIdentifier {
            let hasFailure = title == "全部下载已结束" || body.contains("失败")
            return (.batchSummary, nil, hasFailure)
        }
        if identifier == suspendedIdentifier {
            return (.suspended, nil, false)
        }
        if identifier == quota509Identifier {
            return (.quota509, nil, false)
        }
        if identifier.hasPrefix(galleryPrefix),
           let gid = Int64(identifier.dropFirst(galleryPrefix.count)) {
            let kind: DownloadNotificationKind = title == "下载失败" ? .galleryFailed : .galleryFinished
            return (kind, gid, false)
        }
        if identifier.hasPrefix(archivePrefix),
           let gid = Int64(identifier.dropFirst(archivePrefix.count)) {
            let kind: DownloadNotificationKind = title == "归档下载失败" ? .archiveFailed : .archiveFinished
            return (kind, gid, false)
        }
        return nil
    }

    /// 根据当前任务状态快照，对已投递的下载通知计算消除与更新计划
    public static func reconcile(
        delivered: [DeliveredDownloadNotification],
        snapshot: DownloadNotificationSnapshot
    ) -> DownloadNotificationReconcilePlan {
        var toRemove: [String] = []
        var batchUpdate: BatchSummaryNotificationUpdate?

        let anyGalleryFailed = snapshot.galleryStates.values.contains(DownloadInfo.stateFailed)
        let anyArchiveFailed = snapshot.visibleFailedArchiveGids.contains { gid in
            isArchiveStillFailed(gid: gid, snapshot: snapshot)
        }

        for item in delivered {
            switch item.kind {
            case .galleryFailed:
                guard let gid = item.gid else { continue }
                if snapshot.galleryStates[gid] != DownloadInfo.stateFailed {
                    toRemove.append(item.identifier)
                }

            case .galleryFinished:
                guard let gid = item.gid else { continue }
                if snapshot.galleryStates[gid] != DownloadInfo.stateFinish {
                    toRemove.append(item.identifier)
                }

            case .archiveFailed:
                guard let gid = item.gid else { continue }
                if !isArchiveStillFailed(gid: gid, snapshot: snapshot) {
                    toRemove.append(item.identifier)
                }

            case .archiveFinished:
                guard let gid = item.gid else { continue }
                if snapshot.activeArchiveGids.contains(gid) || snapshot.galleryStates[gid] == nil {
                    toRemove.append(item.identifier)
                }

            case .suspended:
                if snapshot.isAppActive || !snapshot.isSuspended {
                    toRemove.append(item.identifier)
                }

            case .quota509:
                if snapshot.quotaRecovered || (!anyGalleryFailed && !snapshot.hasActiveDownloads) {
                    toRemove.append(item.identifier)
                }

            case .batchSummary:
                let trackedFailedGalleries = uniquePreservingOrder(item.batchFailedGalleryGids)
                let trackedFailedArchives = uniquePreservingOrder(item.batchFailedArchiveGids)
                let hasTrackedFailures = !trackedFailedGalleries.isEmpty || !trackedFailedArchives.isEmpty

                if hasTrackedFailures {
                    let remainingGalleries = trackedFailedGalleries.filter {
                        snapshot.galleryStates[$0] == DownloadInfo.stateFailed
                    }
                    let remainingArchives = trackedFailedArchives.filter {
                        isArchiveStillFailed(gid: $0, snapshot: snapshot)
                    }
                    let remainingCount = Set(remainingGalleries).union(remainingArchives).count
                    if remainingCount == 0 {
                        toRemove.append(item.identifier)
                    } else if remainingGalleries != trackedFailedGalleries || remainingArchives != trackedFailedArchives {
                        let resolvedGalleries = Set(trackedFailedGalleries).subtracting(remainingGalleries)
                        let resolvedArchives = Set(trackedFailedArchives).subtracting(remainingArchives)
                        let newlyFinished = resolvedGalleries.union(resolvedArchives).filter {
                            snapshot.galleryStates[$0] == DownloadInfo.stateFinish
                        }.count
                        let updatedSucceeded = max(0, item.batchSucceededCount) + newlyFinished
                        let (title, body) = batchSummaryContent(succeeded: updatedSucceeded, failed: remainingCount)
                        if title != item.title
                            || body != item.body
                            || remainingGalleries != item.batchFailedGalleryGids
                            || remainingArchives != item.batchFailedArchiveGids
                            || updatedSucceeded != item.batchSucceededCount {
                            batchUpdate = BatchSummaryNotificationUpdate(
                                identifier: item.identifier,
                                title: title,
                                body: body,
                                succeededCount: updatedSucceeded,
                                failedGalleryGids: remainingGalleries,
                                failedArchiveGids: remainingArchives
                            )
                        }
                    }
                } else if item.batchHasFailure {
                    // 旧版汇总通知没有记录具体 gid：全局已无失败项时消除
                    if !anyGalleryFailed && !anyArchiveFailed {
                        toRemove.append(item.identifier)
                    }
                } else if snapshot.galleryStates.isEmpty && snapshot.activeArchiveGids.isEmpty {
                    // 纯成功汇总：下载列表已被全部清空时移除
                    toRemove.append(item.identifier)
                }
            }
        }

        return DownloadNotificationReconcilePlan(
            removeIdentifiers: toRemove,
            batchSummaryUpdate: batchUpdate
        )
    }

    private static func isArchiveStillFailed(gid: Int64, snapshot: DownloadNotificationSnapshot) -> Bool {
        if snapshot.activeArchiveGids.contains(gid) { return false }
        if let state = snapshot.galleryStates[gid],
           state == DownloadInfo.stateFinish || state == DownloadInfo.stateDownload || state == DownloadInfo.stateWait {
            return false
        }
        return snapshot.visibleFailedArchiveGids.contains(gid)
    }

    private static func uniquePreservingOrder(_ list: [Int64]) -> [Int64] {
        var seen: Set<Int64> = []
        var result: [Int64] = []
        for id in list where seen.insert(id).inserted {
            result.append(id)
        }
        return result
    }
}
