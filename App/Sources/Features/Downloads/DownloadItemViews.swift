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

    @ViewBuilder
    private var coverButton: some View {
        if let onOpenDetail {
            GalleryCoverDetailButton(thumbWidth: thumbWidth, action: onOpenDetail)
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
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let info: DownloadInfo
    var showsSize: Bool
    var fileSize: Int64?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            // 仅在辅助功能大字号下换行，常规字号避免 ViewThatFits 双遍测量开销
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 2) { stateLabel; detailLabel }
            } else {
                HStack(spacing: 6) { stateLabel; detailLabel }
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

/// 下载页顶部活跃队列总览数据快照（不可变值，避免收起动画期间文本闪变）
struct DownloadQueueSummarySnapshot: Equatable {
    let title: String
    let metric: String
    let progress: Double?

    @MainActor
    static func make(downloads: DownloadManager, archiveTasks: ArchiveTasksModel) -> DownloadQueueSummarySnapshot? {
        let activeArchives = archiveTasks.items.filter { $0.error == nil }
        let remainingGalleries = (downloads.currentGid == nil ? 0 : 1) + downloads.waitList.count
        let remainingTotal = remainingGalleries + activeArchives.count
        guard remainingTotal > 0 || downloads.isSuspended else { return nil }

        let currentGallery = downloads.currentGid.flatMap { downloads.downloadInfo($0) }
        let bgStatus = BackgroundDownloads.status

        var totalSpeed: Int64 = 0
        if let g = currentGallery, g.state == DownloadInfo.stateDownload, g.speed > 0 {
            totalSpeed += g.speed
        }
        for item in activeArchives where !item.importing {
            if let p = item.progress, !p.paused, p.speed > 0 {
                totalSpeed += p.speed
            }
        }

        // 优先采用持续任务计算的跨画廊加权进度；未启用持续任务时按当前活动项即时计算
        let progress: Double?
        if bgStatus.batchTotal > 0, bgStatus.state == .continuedRunning {
            progress = min(max(bgStatus.overallFraction, 0), 1)
        } else if let g = currentGallery, g.total > 0 {
            progress = Double(min(g.finished, g.total)) / Double(g.total)
        } else if let a = activeArchives.first {
            if a.importing {
                progress = 0.95
            } else if let p = a.progress, p.total > 0 {
                progress = Double(min(p.downloaded, p.total)) / Double(p.total)
            } else {
                progress = nil
            }
        } else {
            progress = nil
        }

        let title: String
        if downloads.isSuspended {
            title = "后台恢复中"
        } else if remainingGalleries > 0 && !activeArchives.isEmpty {
            title = "下载中 · \(remainingGalleries) 画廊 \(activeArchives.count) 归档"
        } else if remainingGalleries > 1 {
            title = "下载中 · 剩余 \(remainingGalleries) 项"
        } else if remainingGalleries == 1 {
            title = "正在下载"
        } else {
            title = activeArchives.count > 1 ? "归档下载 · \(activeArchives.count) 项" : "归档下载中"
        }

        var parts: [String] = []
        if totalSpeed > 0 {
            parts.append(DownloadDisplay.speedText(totalSpeed))
        }
        if currentGallery == nil, activeArchives.first?.importing == true {
            parts.append("解压中")
        } else if remainingTotal == 1 {
            if let g = currentGallery, let eta = DownloadDisplay.remainingText(g.remaining) {
                parts.append(eta)
            } else if let p = activeArchives.first?.progress, !p.paused,
                      let eta = DownloadDisplay.remainingText(p.remaining) {
                parts.append(eta)
            }
        }
        if let progress {
            parts.append("\(Int((progress * 100).rounded()))%")
        }
        let metric = parts.isEmpty ? "准备中…" : parts.joined(separator: " · ")

        return DownloadQueueSummarySnapshot(title: title, metric: metric, progress: progress)
    }
}

/// 下载页顶部活跃队列精简总览卡：单行状态指标 + 线性进度条
struct DownloadQueueSummaryCard: View {
    let summary: DownloadQueueSummarySnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.caption)
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                Text(summary.title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text(summary.metric)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if let progress = summary.progress {
                ProgressView(value: progress, total: 1)
                    .animation(.easeOut(duration: 0.2), value: progress)
            } else {
                ProgressView().progressViewStyle(.linear)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// 独立订阅活跃下载进度的总览卡宿主：把高频进度与速度依赖隔离开，避免驱动整个 `DownloadsTab` 重绘
struct DownloadQueueSummaryHost: View {
    @Environment(AppModel.self) private var model
    let archiveTasks: ArchiveTasksModel
    var isEditing: Bool
    var isListRow: Bool
    @State private var displayedSummary: DownloadQueueSummarySnapshot?
    @State private var hasSynced = false

    private var currentSummary: DownloadQueueSummarySnapshot? {
        guard !isEditing else { return nil }
        return DownloadQueueSummarySnapshot.make(downloads: model.downloads, archiveTasks: archiveTasks)
    }

    var body: some View {
        let current = currentSummary
        let effective = hasSynced ? displayedSummary : current
        Group {
            if let summary = effective {
                if isListRow {
                    DownloadQueueSummaryCard(summary: summary)
                        .id("queue-summary-card")
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 2, trailing: 16))
                        .selectionDisabled()
                        .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
                } else {
                    DownloadQueueSummaryCard(summary: summary)
                        .padding(.top, 4)
                        .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
                }
            }
        }
        .onAppear {
            displayedSummary = current
            hasSynced = true
        }
        .onChange(of: current) { old, new in
            guard hasSynced else { return }
            if (old == nil) != (new == nil) {
                withAnimation(.smooth(duration: 0.28)) {
                    displayedSummary = new
                }
            } else {
                displayedSummary = new
            }
        }
    }
}

/// 下载行进度隔离容器：仅当前活跃下载的 1 行订阅 `downloads.infos`，其余行直接使用结构快照，
/// 避免单页完成或速率刷新驱动下载页其余所有行重绘。
struct DownloadItemSlot<Content: View>: View {
    @Environment(AppModel.self) private var model
    let gid: Int64
    let fallback: DownloadInfo
    @ViewBuilder let content: (DownloadInfo) -> Content

    var body: some View {
        let info = model.downloads.currentGid == gid
            ? (model.downloads.downloadInfo(gid) ?? fallback)
            : fallback
        content(info)
    }
}
