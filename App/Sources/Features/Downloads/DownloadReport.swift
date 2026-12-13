import SwiftUI
import UniformTypeIdentifiers
import EhStorage
import EhSpider

/// 下载目录恢复、导入和数据库合并共用一份结果。仅保留本次操作的明细。
struct DownloadReport: Identifiable {
    let id = UUID()
    var summary = ""
    var checks: [DownloadCheck]
}

struct DownloadReportView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State var report: DownloadReport
    @State private var target: DownloadCheck?
    @State private var showPicker = false
    @State private var busy = false
    @State private var failure: String?

    var body: some View {
        let groups = Dictionary(grouping: report.checks, by: \.outcome)
        NavigationStack {
            List {
                if !report.summary.isEmpty { Section { Text(report.summary) } }
                if report.checks.isEmpty {
                    Text("没有找到可恢复的下载项").foregroundStyle(.secondary)
                }
                if busy { ProgressView("正在核对文件…") }
                ForEach(DownloadCheck.Outcome.allCases, id: \.self) { outcome in
                    if let items = groups[outcome] {
                        Section("\(outcome.rawValue) · \(items.count)") {
                            ForEach(items) { item in row(item) }
                        }
                    }
                }
            }
            .navigationTitle("下载检查结果")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() }.disabled(busy) }
            }
            .fileImporter(isPresented: $showPicker, allowedContentTypes: types) { result in
                guard case let .success(url) = result else {
                    if case let .failure(error) = result { failure = error.localizedDescription }
                    return
                }
                guard let target, let gid = target.gid else { return }
                busy = true
                Task {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer {
                        if scoped { url.stopAccessingSecurityScopedResource() }
                        busy = false
                    }
                    do {
                        guard !model.isMigratingDownloads, model.startupError == nil else {
                            throw SpiderImportError.downloadLocationUnavailable
                        }
                        let info = try await model.downloads.relinkDownload(gid, to: url, archiveDirectory: model.activeArchiveDir)
                        if let i = report.checks.firstIndex(where: { $0.id == target.id }) {
                            report.checks[i] = .init(info, success: .repaired)
                        }
                        model.downloadTags.refresh(model)
                        Haptics.success()
                    } catch { failure = error.localizedDescription }
                }
            }
            .alert("重新关联失败", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("好") {}
            } message: { Text(failure ?? "") }
        }
        .interactiveDismissDisabled(busy)
    }

    private var types: [UTType] {
        let archives = DownloadImportKind.archive.contentTypes
        if let gid = target?.gid, let info = model.downloads.downloadInfo(gid) {
            if DownloadManager.isLocalArchive(info) { return archives }
            if DownloadManager.isLocalAlbum(info) { return [.folder] }
        }
        return [.folder] + archives
    }

    private func row(_ item: DownloadCheck) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(item.name)
            if !item.detail.isEmpty {
                Text(item.detail).font(.subheadline).foregroundStyle(.secondary)
            }
            if let gid = item.gid, let info = model.downloads.downloadInfo(gid),
               item.outcome == .missing || item.outcome == .conflict || item.outcome == .failed {
                Text(DownloadDisplay.isLocal(info)
                     ? "请选择原来的本地文件。无法自动核对内容，原文件将保留。"
                     : "选择含相同画廊元数据的文件夹或 CBZ。原文件将保留。")
                    .font(.caption).foregroundStyle(.secondary)
                Button {
                    target = item
                    showPicker = true
                } label: {
                    Label("重新关联", systemImage: "link").frame(minHeight: 44)
                }
                .buttonStyle(.borderless)
                .disabled(busy)
            }
        }
    }
}
