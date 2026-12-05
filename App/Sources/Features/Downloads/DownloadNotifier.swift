import Foundation
import UIKit
import UserNotifications
import EhStorage
import EhSpider

/// 下载完成通知。对应 Android `DownloadService` 的通知：
/// - 订阅 `DownloadManager.events` 与 `ArchiverDownloader.events`
/// - App 在前台时用 Toast，在后台时发本地通知（`UNUserNotificationCenter`）
/// - 首次有下载开始时请求通知权限；支持隐私模式隐藏标题、批次汇总与点击直达“下载”页
///
/// 接入：在 App 启动时调用一次 `DownloadNotifier.shared.start(model)`（重复调用无副作用），
/// 确保冷启动点按通知也能正确路由到“下载”标签页。
@MainActor
final class DownloadNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = DownloadNotifier()

    nonisolated private static let routeKey = "route"
    nonisolated private static let downloadsRoute = "downloads"
    nonisolated private static let threadID = "ehviewer.downloads"

    private var started = false
    private var authorizationRequested = false
    private var tasks: [Task<Void, Never>] = []
    private weak var model: AppModel?
    /// 当前后台/连续批次的完成与失败计数（队列空闲后汇总并归零）
    private var batchSucceeded = 0
    private var batchFailed = 0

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

    /// 后台持续任务被系统资源回收或后台时间耗尽时，提醒用户下载已暂挂
    func notifyBackgroundSuspended(completed: Int, total: Int) {
        guard !isActive else { return }
        let body: String
        if total > 0 {
            body = "已完成 \(completed)/\(total)，打开应用后将自动继续下载。"
        } else {
            body = "打开应用后将自动继续下载。"
        }
        post(id: "download-suspended", title: "后台下载已暂停", body: body)
    }

    private var isActive: Bool {
        UIApplication.shared.applicationState == .active
    }

    private func title(_ info: DownloadInfo) -> String {
        model?.title(of: info.galleryInfo) ?? (info.title ?? "画廊 \(info.gid)")
    }

    private func handle(_ event: DownloadEvent) {
        guard let model else { return }
        switch event {
        case .started:
            break
        case let .finished(info):
            let ok = info.state == DownloadInfo.stateFinish
            if ok {
                batchSucceeded += 1
                model.syncSidecarMetadata(for: [info.gid])
                model.downloadTags.refresh(model)
            } else {
                batchFailed += 1
            }
            if isActive {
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
                    post(id: "download-\(info.gid)", title: notifTitle, body: notifBody)
                } else {
                    let legacyTag = info.legacy > 0 ? "（剩余 \(info.legacy) 页未完成）" : ""
                    let notifBody = hideTitles ? "1 个画廊下载失败\(legacyTag)" : "\(title(info))\(legacyTag)"
                    post(id: "download-\(info.gid)", title: "下载失败", body: notifBody)
                }
            }
            if model.downloads.isIdle {
                checkBatchFinished(model: model)
            }
        case .got509:
            if isActive {
                model.toast.showError("图片配额已用尽（509），可在“我的”中重置额度")
            } else {
                post(id: "download-509", title: "图片配额已用尽", body: "下载遇到 509 错误，请在“我的”中重置额度后重试。")
            }
        case .progress, .pageFinished, .cancelled:
            if model.downloads.isIdle {
                checkBatchFinished(model: model, silentIfEmpty: true)
            }
        }
    }

    private func handle(_ event: ArchiverEvent) {
        switch event {
        case .progress:
            break
        case let .success(gid, _, _):
            BackgroundDownloads.setArchiveImporting(gid, importing: true)
        case let .imported(gid, _):
            BackgroundDownloads.setArchiveImporting(gid, importing: false)
            batchSucceeded += 1
            guard let model else { return }
            model.syncSidecarMetadata(for: [gid])
            model.downloadTags.refresh(model)
            let name = BackgroundDownloads.archiveTitle(for: gid, model: model)
            if isActive {
                model.toast.show("归档已导入：\(name)", systemImage: "archivebox")
            } else {
                let hideTitles = BackgroundDownloads.shouldHideTitlesOnLockScreen(model: model)
                post(id: "archive-\(gid)", title: "归档下载完成",
                     body: hideTitles ? "1 个归档已解压并导入下载列表" : name)
            }
            checkBatchFinished(model: model)
        case let .failure(gid, _, error):
            BackgroundDownloads.setArchiveImporting(gid, importing: false)
            batchFailed += 1
            guard let model else { return }
            if isActive {
                model.toast.showError("归档下载失败：\(error)")
            } else {
                let hideTitles = BackgroundDownloads.shouldHideTitlesOnLockScreen(model: model)
                let name = BackgroundDownloads.archiveTitle(for: gid, model: model)
                post(id: "archive-\(gid)", title: "归档下载失败",
                     body: hideTitles ? error : "\(name)：\(error)")
            }
            checkBatchFinished(model: model)
        case let .cancelled(gid, _):
            BackgroundDownloads.setArchiveImporting(gid, importing: false)
            if let model { checkBatchFinished(model: model, silentIfEmpty: true) }
        }
    }

    private func checkBatchFinished(model: AppModel, silentIfEmpty: Bool = false) {
        Task { @MainActor in
            let hasArchives = !(await model.archiver.activeGids).isEmpty
            guard model.downloads.isIdle, !hasArchives else { return }
            let succeeded = batchSucceeded
            let failed = batchFailed
            batchSucceeded = 0
            batchFailed = 0
            // 仅在后台且本轮包含多项任务时发汇总通知，避免单本下载连发两条重复通知
            guard !silentIfEmpty, !isActive, succeeded + failed > 1 else { return }
            let summary: String
            if failed == 0 {
                summary = "共完成 \(succeeded) 项任务"
            } else if succeeded == 0 {
                summary = "\(failed) 项任务失败，打开应用可重试"
            } else {
                summary = "成功 \(succeeded) 项，失败 \(failed) 项"
            }
            post(id: "download-all", title: failed == 0 ? "全部下载已完成" : "全部下载已结束", body: summary)
        }
    }

    private func post(id: String, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.threadIdentifier = Self.threadID
        content.userInfo = [Self.routeKey: Self.downloadsRoute]
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { _ in }
    }

    // MARK: UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // 前台已有应用内 Toast 反馈，不重复弹出系统横幅
        completionHandler([])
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
            }
        }
        completionHandler()
    }
}
