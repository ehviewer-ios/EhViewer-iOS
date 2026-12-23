import Foundation
import SwiftUI
import EhCore
import EhStorage
import EhSpider

/// 下载列表的标签筛选。对应 Android `DownloadsScene.mLabel`（null 为默认标签）+ "全部"
enum DownloadLabelFilter: Hashable, Sendable {
    case all
    case defaultLabel
    case label(String)

    /// 持久化编码（@AppStorage）
    var storageValue: String {
        switch self {
        case .all: return ""
        case .defaultLabel: return "\u{1}default"
        case let .label(l): return l
        }
    }

    init(storageValue: String) {
        switch storageValue {
        case "": self = .all
        case "\u{1}default": self = .defaultLabel
        default: self = .label(storageValue)
        }
    }

    /// 导入 / 新建下载时使用的标签
    var labelValue: String? {
        if case let .label(l) = self { return l }
        return nil
    }

    func matches(_ info: DownloadInfo) -> Bool {
        switch self {
        case .all: return true
        case .defaultLabel: return info.label == nil
        case let .label(l): return info.label == l
        }
    }
}

/// 按状态筛选。对应 Android 菜单 download_done / not_started / waiting / downloading / failed / local_import
enum DownloadStateFilter: String, CaseIterable, Hashable, Sendable {
    case all, finished, notStarted, waiting, downloading, failed, localImport

    var title: String {
        switch self {
        case .all: return "全部状态"
        case .finished: return "已完成"
        case .notStarted: return "未开始"
        case .waiting: return "等待中"
        case .downloading: return "下载中"
        case .failed: return "失败"
        case .localImport: return "本地导入"
        }
    }

    var systemImage: String {
        switch self {
        case .all: return "tray.full"
        case .finished: return "checkmark.circle"
        case .notStarted: return "pause.circle"
        case .waiting: return "clock"
        case .downloading: return "arrow.down.circle"
        case .failed: return "exclamationmark.circle"
        case .localImport: return "square.and.arrow.down"
        }
    }

    func matches(_ info: DownloadInfo) -> Bool {
        switch self {
        case .all: return true
        case .finished: return info.state == DownloadInfo.stateFinish
        case .notStarted: return info.state == DownloadInfo.stateNone
        case .waiting: return info.state == DownloadInfo.stateWait
        case .downloading: return info.state == DownloadInfo.stateDownload
        case .failed: return info.state == DownloadInfo.stateFailed
        case .localImport: return DownloadManager.isLocalOnly(info)
        }
    }
}

/// 排序。对应 Android 菜单 sort_by_*
enum DownloadSortOrder: String, CaseIterable, Hashable, Sendable {
    case `default`, timeDesc, timeAsc, gidDesc, gidAsc, ratingDesc, ratingAsc, nameAsc, nameDesc, sizeDesc, sizeAsc

    var title: String {
        switch self {
        case .default: return "默认"
        case .timeDesc: return "添加时间（新→旧）"
        case .timeAsc: return "添加时间（旧→新）"
        case .gidDesc: return "画廊 ID（大→小）"
        case .gidAsc: return "画廊 ID（小→大）"
        case .ratingDesc: return "评分（高→低）"
        case .ratingAsc: return "评分（低→高）"
        case .nameAsc: return "名称（A→Z）"
        case .nameDesc: return "名称（Z→A）"
        case .sizeDesc: return "文件大小（大→小）"
        case .sizeAsc: return "文件大小（小→大）"
        }
    }

    var needsFileSize: Bool { self == .sizeAsc || self == .sizeDesc }

    /// 稳定排序；文件大小未知的排在最后
    func sorted(_ list: [DownloadInfo], title: (DownloadInfo) -> String, size: (Int64) -> Int64?) -> [DownloadInfo] {
        func cmp(_ a: DownloadInfo, _ b: DownloadInfo) -> Bool? {
            switch self {
            case .default: return nil
            case .timeDesc: return a.time == b.time ? nil : a.time > b.time
            case .timeAsc: return a.time == b.time ? nil : a.time < b.time
            case .gidDesc: return a.gid == b.gid ? nil : a.gid > b.gid
            case .gidAsc: return a.gid == b.gid ? nil : a.gid < b.gid
            case .ratingDesc: return a.rating == b.rating ? nil : a.rating > b.rating
            case .ratingAsc: return a.rating == b.rating ? nil : a.rating < b.rating
            case .nameAsc, .nameDesc:
                let r = title(a).localizedStandardCompare(title(b))
                if r == .orderedSame { return nil }
                return self == .nameAsc ? r == .orderedAscending : r == .orderedDescending
            case .sizeAsc, .sizeDesc:
                let sa = size(a.gid), sb = size(b.gid)
                switch (sa, sb) {
                case (nil, nil): return nil
                case (nil, _): return false
                case (_, nil): return true
                case let (x?, y?):
                    if x == y { return nil }
                    return self == .sizeAsc ? x < y : x > y
                }
            }
        }
        guard self != .default else { return list }
        return list.enumerated().sorted { l, r in
            cmp(l.element, r.element) ?? (l.offset < r.offset)
        }.map(\.element)
    }
}

/// 下载项的显示辅助
@MainActor
enum DownloadDisplay {
    /// 导入的压缩包复制到的目录（随隐私模式位于 Application Support/archive 或 Documents/archive）
    static func importedArchiveDirectory(_ model: AppModel) -> URL {
        model.activeArchiveDir ?? model.directories.privateArchiveDirURL
    }

    /// 只读检查不创建目录，避免每条菜单都设置一次备份属性。
    static func archiveIndex(_ model: AppModel) -> DownloadArchiveIndex {
        let dir = model.isDownloadHidden ? model.directories.privateArchiveDirURL : model.directories.publicArchiveDirURL
        return DownloadArchiveIndex(infos: model.downloads.infos, directory: dir)
    }

    /// 是否是本地导入（压缩包 / 相册）
    static func isLocal(_ info: DownloadInfo) -> Bool { DownloadManager.isLocalOnly(info) }

    /// 用于 GalleryRow / GalleryGridCell 显示的 GalleryInfo：
    /// 本地相册保持 `thumb == DownloadManager.localThumb`，交由 `ImageRequest.eh` 走 `eh-local-thumb://` 异步读盘，
    /// 避免滚动时在主线程同步查库与检测目录；页数取总页数
    static func galleryInfo(for info: DownloadInfo, model: AppModel) -> GalleryInfo {
        var gi = info.galleryInfo
        if info.total > 0 { gi.pages = info.total }
        if info.rating < 0 { gi.rating = 0 }
        return gi
    }

    static func stateText(_ info: DownloadInfo) -> String {
        switch info.state {
        case DownloadInfo.stateNone: return "未开始"
        case DownloadInfo.stateWait: return "等待中"
        case DownloadInfo.stateDownload: return "下载中"
        case DownloadInfo.stateFinish: return DownloadDisplay.isLocal(info) ? "本地导入" : "已完成"
        case DownloadInfo.stateFailed:
            return info.legacy > 0 ? "失败（\(info.legacy) 页未完成）" : "失败"
        default: return ""
        }
    }

    static func stateColor(_ info: DownloadInfo) -> Color {
        switch info.state {
        case DownloadInfo.stateFinish: return .green
        case DownloadInfo.stateFailed: return .red
        case DownloadInfo.stateDownload: return .accentColor
        default: return .secondary
        }
    }

    /// 可以开始（右滑 / 批量开始）
    static func canStart(_ info: DownloadInfo) -> Bool {
        !isLocal(info) && (info.state == DownloadInfo.stateNone || info.state == DownloadInfo.stateFailed)
    }

    /// 可以暂停
    static func canStop(_ info: DownloadInfo) -> Bool {
        info.state == DownloadInfo.stateWait || info.state == DownloadInfo.stateDownload
    }

    static func byteText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(bytes, 0), countStyle: .file)
    }

    static func speedText(_ bytesPerSecond: Int64) -> String {
        byteText(bytesPerSecond) + "/s"
    }

    private static let hourMinuteRemainingFormatter: DateComponentsFormatter = {
        let f = DateComponentsFormatter()
        f.allowedUnits = [.hour, .minute]
        f.unitsStyle = .abbreviated
        f.maximumUnitCount = 2
        return f
    }()

    private static let minuteSecondRemainingFormatter: DateComponentsFormatter = {
        let f = DateComponentsFormatter()
        f.allowedUnits = [.minute, .second]
        f.unitsStyle = .abbreviated
        f.maximumUnitCount = 2
        return f
    }()

    /// 剩余时间（毫秒）→ 文本
    static func remainingText(_ ms: Int64) -> String? {
        guard ms > 0, ms < 100 * 24 * 3600 * 1000 else { return nil }
        let formatter = ms >= 3600_000 ? hourMinuteRemainingFormatter : minuteSecondRemainingFormatter
        return formatter.string(from: TimeInterval(ms) / 1000).map { "剩余 \($0)" }
    }
}

/// 已完成下载的文件大小（后台计算并缓存）。对应 Android `DownloadListInfosExecutor.calculateDownloadDirSize`
@MainActor @Observable
final class DownloadSizeCache {
    private(set) var revision = 0
    private(set) var sizes: [Int64: Int64] = [:] {
        didSet { revision &+= 1 }
    }
    @ObservationIgnored private var paths: [Int64: URL] = [:]

    func size(_ gid: Int64) -> Int64? { sizes[gid] }

    /// 一次索引根目录，分批返回结果。退出下载页或切换排序时停止后续批次。
    func refresh(model: AppModel) async {
        guard !model.isMigratingDownloads, let root = model.downloads.location.root else { return }
        let infos = model.downloads.infos
        let db = model.database
        let archiveIndex = DownloadDisplay.archiveIndex(model)
        let cached = paths
        let scan = Task.detached(priority: .utility) { () -> ([Int64], [(Int64, URL)])? in
            guard let index = try? DownloadDirectoryIndex(root: root, database: db) else { return nil }
            var stale = Set(cached.keys)
            var pending: [(Int64, URL)] = []
            var archives = archiveIndex
            for (gid, info) in infos where info.state == DownloadInfo.stateFinish {
                guard !Task.isCancelled else { return nil }
                let url = DownloadManager.isLocalArchive(info)
                    ? try? archives.url(for: info)
                    : try? index.directory(for: gid)
                guard let url else { continue }
                if cached[gid] == url { stale.remove(gid) }
                else { pending.append((gid, url)) }
            }
            return (Array(stale), pending)
        }
        let result = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
        guard !Task.isCancelled, let (stale, pending) = result else { return }
        if !stale.isEmpty {
            for gid in stale { paths.removeValue(forKey: gid) }
            sizes = sizes.filter { paths[$0.key] != nil }
        }
        for start in stride(from: 0, to: pending.count, by: 64) {
            guard !Task.isCancelled, !model.isMigratingDownloads else { return }
            let batch = pending[start..<min(start + 64, pending.count)]
            let values = await Task.detached(priority: .utility) {
                Dictionary(uniqueKeysWithValues: batch.map { ($0.0, Self.computeSize($0.1)) })
            }.value
            guard !Task.isCancelled, !model.isMigratingDownloads, model.downloads.location.root == root else { return }
            for (gid, url) in batch { paths[gid] = url }
            sizes.merge(values) { _, new in new }
        }
    }

    func invalidate(_ gid: Int64) {
        paths.removeValue(forKey: gid)
        sizes.removeValue(forKey: gid)
    }

    nonisolated static func computeSize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            return Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        var total: Int64 = 0
        let keys: [URLResourceKey] = [.fileSizeKey, .isRegularFileKey]
        if let e = fm.enumerator(at: url, includingPropertiesForKeys: keys) {
            for case let f as URL in e {
                guard let v = try? f.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { continue }
                total += Int64(v.fileSize ?? 0)
            }
        }
        return total
    }
}
