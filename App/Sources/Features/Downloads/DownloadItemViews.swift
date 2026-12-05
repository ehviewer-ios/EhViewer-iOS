import SwiftUI
import EhCore
import EhStorage
import EhSpider

/// 下载列表行：复用 GalleryRow，底部为状态 / 进度条 / 速度 / 标签；行尾为开始 / 暂停按钮（正常 HStack 布局，适配大字号）。
/// 点击行阅读，点击封面进入详情。对应 Android `DownloadAdapter`（详情模式）
struct DownloadItemRow: View {
    @Environment(AppModel.self) private var model
    let info: DownloadInfo
    var showsLabel: Bool
    var showsSize: Bool
    var fileSize: Int64?
    var isEditing: Bool
    /// 点击行（非编辑状态）
    var onOpen: () -> Void
    /// 点击封面：进入画廊详情（本地导入的项目没有详情，为 nil）。对应 Android `DownloadHolder` 点击 thumb
    var onOpenDetail: (() -> Void)? = nil
    var onStart: () -> Void
    var onStop: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            if isEditing {
                rowContent
            } else {
                Button(action: onOpen) {
                    rowContent.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("download-item")
                .overlay(alignment: .topLeading) { coverButton }
                .accessibilityActions {
                    if let onOpenDetail { Button("查看详情", action: onOpenDetail) }
                }
                controlButton
            }
        }
    }

    private var thumbWidth: CGFloat { model.setting(\.detailSize) == .short ? 64 : 84 }

    /// 盖在封面上的透明按钮（与行按钮是兄弟视图，不嵌套），右下角轻量提示可进详情
    @ViewBuilder
    private var coverButton: some View {
        if let onOpenDetail {
            Button(action: onOpenDetail) {
                ZStack(alignment: .bottomTrailing) {
                    Color.clear
                    Image(systemName: "info")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 18, height: 18)
                        .background(.black.opacity(0.5), in: Circle())
                        .padding(3)
                }
                .frame(width: thumbWidth, height: thumbWidth / GalleryCellStyle.coverAspect)
                .contentShape(Rectangle())
            }
            .buttonStyle(CoverPressStyle())
            // GalleryRow 的上内边距
            .padding(.top, 4)
            // VoiceOver 通过行上的“查看详情”操作
            .accessibilityHidden(true)
        }
    }

    private var rowContent: some View {
        GalleryRow(info: DownloadDisplay.galleryInfo(for: info, model: model), thumbWidth: thumbWidth) {
            VStack(alignment: .leading, spacing: 4) {
                if showsLabel, let label = info.label {
                    Label(label, systemImage: "tag")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                DownloadProgressAccessory(info: info, showsSize: showsSize, fileSize: fileSize)
            }
        }
    }

    @ViewBuilder
    private var controlButton: some View {
        if DownloadDisplay.canStop(info) {
            DownloadControlButton(systemImage: "pause.circle.fill", title: "暂停", action: onStop)
        } else if DownloadDisplay.canStart(info) {
            DownloadControlButton(systemImage: "play.circle.fill", title: "开始", action: onStart)
        }
    }
}

/// 封面按钮按下时压暗封面
private struct CoverPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.overlay {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(.black.opacity(configuration.isPressed ? 0.25 : 0))
        }
    }
}

/// 行内开始 / 暂停按钮：触控区不小于 44pt（触感由列表统一处理）
struct DownloadControlButton: View {
    let systemImage: String
    let title: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.title2)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(Text(title))
    }
}

/// 状态文本 + 进度条 + 速度
struct DownloadProgressAccessory: View {
    let info: DownloadInfo
    var showsSize: Bool
    var fileSize: Int64?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            // 大字号时状态与详情换行显示
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { stateLabel; detailLabel }
                VStack(alignment: .leading, spacing: 2) { stateLabel; detailLabel }
            }
            if showsProgress {
                if info.total > 0 {
                    ProgressView(value: Double(min(info.finished, info.total)), total: Double(info.total))
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
            }
        }
    }

    private var stateLabel: some View {
        Text(DownloadDisplay.stateText(info))
            .font(.caption.weight(.medium))
            .foregroundStyle(DownloadDisplay.stateColor(info))
    }

    @ViewBuilder
    private var detailLabel: some View {
        if let detail = detailText {
            Text(detail)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private var showsProgress: Bool {
        info.state == DownloadInfo.stateDownload
            || (info.state == DownloadInfo.stateWait && info.total > 0)
            || (info.state == DownloadInfo.stateFailed && info.total > 0)
    }

    private var detailText: String? {
        var parts: [String] = []
        switch info.state {
        case DownloadInfo.stateDownload:
            if info.total > 0 { parts.append("\(info.finished)/\(info.total)") }
            parts.append(DownloadDisplay.speedText(max(info.speed, 0)))
            if let r = DownloadDisplay.remainingText(info.remaining) { parts.append(r) }
        case DownloadInfo.stateWait, DownloadInfo.stateFailed, DownloadInfo.stateNone:
            if info.total > 0 { parts.append("\(info.finished)/\(info.total)") }
        case DownloadInfo.stateFinish:
            if showsSize {
                if info.total > 0 { parts.append("\(info.total) 页") }
                if let fileSize { parts.append(DownloadDisplay.byteText(fileSize)) }
            }
        default:
            break
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// 网格单元：复用 GalleryGridCell，封面底部叠加状态与进度条。对应 Android `DownloadAdapter`（缩略图模式）
struct DownloadGridItem: View {
    @Environment(AppModel.self) private var model
    let info: DownloadInfo
    var isEditing = false
    var isSelected = false

    var body: some View {
        GalleryGridCell(info: DownloadDisplay.galleryInfo(for: info, model: model),
                        isEditing: isEditing, isSelected: isSelected) {
            if info.state != DownloadInfo.stateFinish {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Image(systemName: symbol)
                        Text(shortText).lineLimit(1)
                    }
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    if info.state == DownloadInfo.stateDownload || info.total > 0 {
                        ProgressView(value: info.total > 0 ? Double(min(info.finished, info.total)) : 0,
                                     total: Double(max(info.total, 1)))
                            .tint(.white)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.black.opacity(0.55))
            }
        }
    }

    private var symbol: String {
        switch info.state {
        case DownloadInfo.stateDownload: return "arrow.down"
        case DownloadInfo.stateWait: return "clock"
        case DownloadInfo.stateFailed: return "exclamationmark.triangle"
        default: return "pause"
        }
    }

    private var shortText: String {
        if info.state == DownloadInfo.stateDownload {
            let progress = info.total > 0 ? "\(info.finished)/\(info.total) · " : ""
            return progress + DownloadDisplay.speedText(max(info.speed, 0))
        }
        return DownloadDisplay.stateText(info)
    }
}

/// 下载页顶部活跃队列总览卡：展示本轮加权总进度、合并速率与剩余时间
struct DownloadQueueSummaryCard: View {
    @Environment(AppModel.self) private var model
    let archiveTasks: ArchiveTasksModel
    var onPauseAll: () -> Void
    var onResumeAll: () -> Void

    private var downloads: DownloadManager { model.downloads }
    private var bgStatus: BackgroundDownloadStatus { BackgroundDownloads.status }

    private var activeArchives: [ArchiveTasksModel.Item] {
        archiveTasks.items.filter { $0.error == nil }
    }

    private var currentGallery: DownloadInfo? {
        downloads.currentGid.flatMap { downloads.downloadInfo($0) }
    }

    private var remainingGalleries: Int {
        (downloads.currentGid == nil ? 0 : 1) + downloads.waitList.count
    }

    private var remainingTotal: Int {
        remainingGalleries + activeArchives.count
    }

    private var isVisible: Bool {
        remainingTotal > 0 || downloads.isSuspended
    }

    private var totalSpeed: Int64 {
        var bytes: Int64 = 0
        if let g = currentGallery, g.state == DownloadInfo.stateDownload, g.speed > 0 {
            bytes += g.speed
        }
        for item in activeArchives where !item.importing {
            if let p = item.progress, !p.paused, p.speed > 0 {
                bytes += p.speed
            }
        }
        return bytes
    }

    /// 优先采用持续任务计算的跨画廊加权进度；未启用持续任务时按当前活动项即时计算
    private var progressFraction: Double? {
        if bgStatus.batchTotal > 0, bgStatus.state == .continuedRunning {
            return min(max(bgStatus.overallFraction, 0), 1)
        }
        if let g = currentGallery, g.total > 0 {
            return Double(min(g.finished, g.total)) / Double(g.total)
        }
        if let a = activeArchives.first {
            if a.importing { return 0.95 }
            if let p = a.progress, p.total > 0 {
                return Double(min(p.downloaded, p.total)) / Double(p.total)
            }
        }
        return nil
    }

    private var headerTitle: String {
        if downloads.isSuspended { return "后台暂停中，正在恢复" }
        if remainingGalleries > 0 && !activeArchives.isEmpty {
            return "正在下载（\(remainingGalleries) 画廊 · \(activeArchives.count) 归档）"
        }
        if remainingGalleries > 0 {
            return remainingGalleries > 1 ? "正在下载（剩余 \(remainingGalleries) 个画廊）" : "正在下载画廊"
        }
        return activeArchives.count > 1 ? "归档下载中（\(activeArchives.count) 个）" : "归档下载中"
    }

    private var metricSummary: String {
        var parts: [String] = []
        if totalSpeed > 0 {
            parts.append(DownloadDisplay.speedText(totalSpeed))
        }
        if let g = currentGallery {
            if g.total > 0 { parts.append("当前 \(g.finished)/\(g.total) 页") }
            if let eta = DownloadDisplay.remainingText(g.remaining) { parts.append(eta) }
        } else if let a = activeArchives.first {
            if a.importing {
                parts.append("正在解压导入")
            } else if let p = a.progress {
                if p.total > 0 {
                    parts.append("\(DownloadDisplay.byteText(p.downloaded))/\(DownloadDisplay.byteText(p.total))")
                }
                if !p.paused, let eta = DownloadDisplay.remainingText(p.remaining) {
                    parts.append(eta)
                }
            }
        }
        if downloads.waitList.count > 0 {
            parts.append("队列等待 \(downloads.waitList.count)")
        }
        if bgStatus.batchTotal > 1 {
            parts.append("本轮完成 \(bgStatus.batchCompleted)/\(bgStatus.batchTotal)")
        }
        if bgStatus.batchFailed > 0 {
            parts.append("\(bgStatus.batchFailed) 项失败")
        }
        return parts.isEmpty ? "正在准备连接…" : parts.joined(separator: " · ")
    }

    var body: some View {
        if isVisible {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle.fill")
                        .foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                    Text(headerTitle)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let fraction = progressFraction {
                        Text("\(Int((fraction * 100).rounded()))%")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    if !downloads.isIdle {
                        Button("暂停全部", action: onPauseAll)
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                    } else if downloads.allInfoList.contains(where: DownloadDisplay.canStart) {
                        Button("继续全部", action: onResumeAll)
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                    }
                }

                if let fraction = progressFraction {
                    ProgressView(value: fraction, total: 1)
                } else {
                    ProgressView().progressViewStyle(.linear)
                }

                Text(metricSummary)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .accessibilityElement(children: .contain)
        }
    }
}
