import SwiftUI
import Network
import EhCore
import EhSpider

/// 共享「移动网络流量提醒」与下载诊断的网络状态，不记录网络名称或地址。
final class CellularPathObserver: @unchecked Sendable {
    static let shared = CellularPathObserver()
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var _isCellular = false
    private var connection = "检测中"
    var downloadConnection: String { lock.withLock { connection } }
    private var _warnedThisSession = false

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let cellular = path.status == .satisfied && path.usesInterfaceType(.cellular) && !path.usesInterfaceType(.wifi)
            let status: String
            if path.status == .requiresConnection { status = "等待连接" }
            else if path.status != .satisfied { status = "离线" }
            else if cellular { status = "蜂窝" }
            else if path.usesInterfaceType(.wifi) { status = "Wi-Fi" }
            else { status = "已连接" }
            self.lock.withLock {
                self.connection = status + (path.isConstrained ? "（低数据）" : "")
                if !cellular { self._warnedThisSession = false }
                self._isCellular = cellular
            }
        }
        monitor.start(queue: DispatchQueue(label: "EhViewer.CellularObserver", qos: .utility))
    }

    /// 处于蜂窝网络且本次蜂窝会话尚未提醒过时返回 true
    func consumeWarningIfNeeded() -> Bool {
        lock.withLock {
            guard _isCellular, !_warnedThisSession else { return false }
            _warnedThisSession = true
            return true
        }
    }
}

/// 打开阅读器的请求
struct ReaderRequest: Identifiable, Hashable {
    enum Source: Hashable {
        /// 在线画廊（若已下载会自动读取下载目录）
        case gallery(GalleryInfo)
        /// 本地目录（导入的文件夹）
        case directory(URL, title: String)
        /// zip 归档
        case archive(URL, title: String, gid: Int64? = nil)
    }

    let id = UUID()
    var source: Source
    /// 起始页（从 0 开始）；nil 表示使用阅读进度
    var startPage: Int?
}

/// 跨功能操作入口。各功能通过 AppModel 调用，具体实现由对应模块接入
extension AppModel {
    /// 打开阅读器（由 RootView 以 fullScreenCover 展示）
    func openReader(_ request: ReaderRequest) {
        if case let .gallery(info) = request.source,
           downloads.downloadState(info.gid) != DownloadInfo.stateFinish {
            warnCellularIfNeeded()
        }
        readerRequest = request
    }

    func openReader(_ info: GalleryInfo, page: Int? = nil) {
        openReader(ReaderRequest(source: .gallery(info), startPage: page))
    }

    /// 开始下载画廊。label 为 nil 时：若设置了默认标签则用它，否则沿用最近使用的标签（若仍存在）
    func startDownload(_ info: GalleryInfo, label: String? = nil) {
        guard !isMigratingDownloads else {
            toast.showError("正在迁移下载，请稍后重试")
            return
        }
        let resolved: String?
        if let label {
            resolved = label
        } else if settings.hasDefaultDownloadLabel {
            resolved = settings.defaultDownloadLabel
        } else if let recent = settings.recentDownloadLabel, downloads.containLabel(recent) {
            resolved = recent
        } else {
            resolved = nil
        }
        downloads.startDownload(info, label: resolved)
        if let resolved { settings.recentDownloadLabel = resolved }
        Haptics.success()
        warnCellularIfNeeded()
        DownloadNotifier.shared.requestAuthorizationIfNeeded()
    }

    /// 开启「移动网络流量提醒」且处于蜂窝网络时给出一次轻提示
    func warnCellularIfNeeded() {
        guard settings.cellularNetworkWarning, CellularPathObserver.shared.consumeWarningIfNeeded() else { return }
        toast.show("当前使用移动网络，注意流量消耗", systemImage: "antenna.radiowaves.left.and.right")
    }

    /// 画廊在下载列表中的状态（DownloadInfo.STATE_*）；nil 表示未下载
    func downloadState(gid: Int64) -> Int? {
        downloads.containDownloadInfo(gid) ? downloads.downloadState(gid) : nil
    }

    /// 下载归档 zip（获取下载链接后调用），完成后自动解压并登记为已下载
    func startArchiveDownload(_ info: GalleryInfo, url: String) {
        guard !isMigratingDownloads else {
            toast.showError("正在迁移下载，请稍后重试")
            return
        }
        Task {
            DownloadNotifier.shared.requestAuthorizationIfNeeded()
            DownloadNotifier.shared.archiveDidStart(gid: info.gid)
            warnCellularIfNeeded()
            _ = await archiver.start(info, url: url)
            let name = title(of: info)
            BackgroundDownloads.archiveStarted(gid: info.gid, title: name)
            toast.show("开始下载归档：\(name)", systemImage: "archivebox")
        }
    }

    /// 从下载列表删除（可选删除文件）
    func deleteDownload(gid: Int64, deleteFiles: Bool = false) {
        downloads.deleteDownload(gid, deleteFiles: deleteFiles)
    }

    /// 阅读进度（起始页，从 0 开始）；与 GalleryLoader 一致：取下载目录 .ehviewer 与阅读缓存中较大者。无进度返回 nil
    func readProgress(gid: Int64) async -> Int? {
        let downloadDir = downloads.downloadDirectory(for: gid)
        let cacheDir = directories.spiderInfoCacheDir
        let page = await Task.detached { () -> Int in
            var best = 0
            if let downloadDir,
               let info = SpiderInfo.read(contentsOf: downloadDir.appendingPathComponent(SpiderNaming.spiderInfoFilename),
                                          includePTokens: false) {
                best = max(best, info.startPage)
            }
            if let cacheDir, let info = SpiderInfoCache(directory: cacheDir).read(gid: gid) {
                best = max(best, info.startPage)
            }
            return best
        }.value
        return page > 0 ? page : nil
    }
}
