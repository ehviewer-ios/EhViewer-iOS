import SwiftUI
import EhCore
import EhNetwork

/// 全部预览（分页加载 ?p=）。对应 Android `GalleryPreviewsScene`
struct GalleryPreviewsView: View {
    @Environment(AppModel.self) private var model
    @State private var vm: GalleryPreviewsModel
    @State private var showJump = false
    /// 跳页完成后需要定位到的预览序号
    @State private var scrollTarget: Int?

    init(detail: GalleryDetail) {
        _vm = State(initialValue: GalleryPreviewsModel(detail: detail))
    }

    private var jumpByImagePage: Bool { vm.detail.info.pages > 1 }
    private var maxJumpValue: Int { jumpByImagePage ? vm.detail.info.pages : max(vm.totalPages, 1) }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Color.clear.frame(height: 0).id("preview-top")

                if vm.firstPage > 0 {
                    Button {
                        let anchor = vm.items.first?.position
                        Task {
                            await vm.loadPrevious(model)
                            if let anchor {
                                proxy.scrollTo(anchor, anchor: .top)
                            }
                        }
                    } label: {
                        if vm.loadingPrevious {
                            ProgressView()
                        } else {
                            Label("加载上一分页（\(vm.firstPage)/\(vm.totalPages)）", systemImage: "arrow.up")
                        }
                    }
                    .buttonStyle(.bordered)
                    .padding(.top, 8)
                }

                LazyVGrid(columns: [GridItem(.adaptive(minimum: vm.isLarge ? 140 : 96), spacing: 10)], spacing: 14) {
                    ForEach(vm.items, id: \.position) { preview in
                        Button {
                            model.openReader(vm.detail.info, page: preview.position)
                        } label: {
                            DetailPreviewCell(preview: preview, referer: model.site.referer)
                        }
                        .buttonStyle(.plain)
                        .id(preview.position)
                        .accessibilityLabel("第 \(preview.position + 1) 页")
                    }
                }
                .padding(.horizontal)
                .padding(.top, 8)

                footer.padding(.bottom, 20)
            }
            .onChange(of: scrollTarget) { _, target in
                guard let target else { return }
                scrollTarget = nil
                withAnimation {
                    if target >= 0 {
                        proxy.scrollTo(target, anchor: .top)
                    } else {
                        proxy.scrollTo("preview-top", anchor: .top)
                    }
                }
            }
        }
        .navigationTitle(vm.detail.info.pages > 0 ? "预览（\(vm.detail.info.pages)）" : "预览")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showJump = true
                } label: {
                    Label("跳页", systemImage: "arrow.right.to.line")
                }
                .disabled(vm.totalPages <= 1 && vm.detail.info.pages <= 1)
            }
        }
        .sheet(isPresented: $showJump) {
            PreviewJumpSheet(
                title: jumpByImagePage ? "跳转到页码" : "跳转到预览分页",
                maxNumber: maxJumpValue,
                unit: jumpByImagePage ? "页" : "个预览分页"
            ) { value in
                Task {
                    if jumpByImagePage {
                        let target = await vm.jumpToImage(position: value - 1, model)
                        if let target { scrollTarget = target }
                    } else {
                        await vm.jump(to: value - 1, model)
                        scrollTarget = -1
                    }
                }
            }
        }
        .onChange(of: model.router.dismissSheetsTick) { _, _ in
            showJump = false
        }
        .refreshable { await vm.jump(to: vm.firstPage, model) }
        .task { await vm.loadInitial(model) }
    }

    @ViewBuilder
    private var footer: some View {
        if vm.isLoading {
            ProgressView().padding()
        } else if let error = vm.error {
            VStack(spacing: 6) {
                Text(error.localizedDescription).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("重试") { Task { await vm.loadNext(model) } }.font(.footnote)
            }
            .padding()
        } else if vm.hasNext {
            Color.clear.frame(height: 1)
                .onAppear { Task { await vm.loadNext(model) } }
        } else if !vm.items.isEmpty {
            Text("没有更多了").font(.footnote).foregroundStyle(.tertiary).padding()
        } else {
            EmptyStateView(title: "没有预览", systemImage: "photo.on.rectangle")
        }
    }
}

/// 预览单元：缩略图 + 页码
struct DetailPreviewCell: View {
    let preview: GalleryPreview
    let referer: String

    var body: some View {
        VStack(spacing: 4) {
            PreviewThumbnail(preview: preview, referer: referer)
                .frame(maxWidth: .infinity)
                .frame(height: 140, alignment: .bottom)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            Text("\(preview.position + 1)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("第 \(preview.position + 1) 页")
        .accessibilityAddTraits(.isImage)
    }
}

// MARK: - ViewModel

@MainActor @Observable
final class GalleryPreviewsModel {
    let detail: GalleryDetail
    /// 已加载的连续页范围 [firstPage, lastPage]
    private(set) var firstPage = 0
    private(set) var lastPage = -1
    private(set) var pages: [Int: [GalleryPreview]] = [:]
    private(set) var totalPages: Int
    private(set) var isLarge: Bool
    private(set) var isLoading = false
    private(set) var loadingPrevious = false
    private(set) var error: Error?
    @ObservationIgnored private var generation = 0
    /// 跨跳页保留容量。末页可能只有一张，不能用它的数量估算。
    private var previewsPerPage: Int?

    init(detail: GalleryDetail) {
        self.detail = detail
        totalPages = detail.previewPages
        isLarge = detail.previewSet?.isLarge ?? false
        if let set = detail.previewSet, !set.isEmpty {
            previewsPerPage = set.items.count
            pages[0] = set.items
            lastPage = 0
        }
    }

    var items: [GalleryPreview] {
        guard lastPage >= firstPage else { return [] }
        return (firstPage...lastPage).flatMap { pages[$0] ?? [] }
    }

    var hasNext: Bool { lastPage + 1 < totalPages || (lastPage < 0 && error == nil) }

    func loadInitial(_ app: AppModel) async {
        if lastPage < 0 { await loadNext(app) }
    }

    private func fetch(_ page: Int, _ app: AppModel) async throws -> (items: [GalleryPreview], previewPages: Int, isLarge: Bool) {
        let url = EhURL.galleryDetail(app.site, gid: detail.gid, token: detail.token, page: page)
        let r = try await app.api.getPreviewSet(url: url)
        return (r.previewSet.items, r.previewPages, r.previewSet.isLarge)
    }

    func loadNext(_ app: AppModel) async {
        guard !isLoading else { return }
        let page = lastPage + 1
        guard totalPages == 0 || page < totalPages else { return }
        let gen = generation
        isLoading = true
        defer { if gen == generation { isLoading = false } }
        do {
            let r = try await fetch(page, app)
            guard gen == generation else { return }
            if r.previewPages > 0 { totalPages = r.previewPages }
            isLarge = r.isLarge
            rememberCapacity(page: page, items: r.items)
            pages[page] = r.items
            lastPage = page
            error = nil
        } catch {
            guard gen == generation else { return }
            if !GalleryDetailModel.isCancellation(error) { self.error = error }
        }
    }

    func loadPrevious(_ app: AppModel) async {
        guard !loadingPrevious, firstPage > 0 else { return }
        let gen = generation
        let page = firstPage - 1
        loadingPrevious = true
        defer { if gen == generation { loadingPrevious = false } }
        do {
            let r = try await fetch(page, app)
            guard gen == generation else { return }
            if r.previewPages > 0 { totalPages = r.previewPages }
            isLarge = r.isLarge
            rememberCapacity(page: page, items: r.items)
            pages[page] = r.items
            firstPage = page
        } catch {
            guard gen == generation else { return }
            if !GalleryDetailModel.isCancellation(error) { app.toast.error(error) }
        }
    }

    private func rememberCapacity(page: Int, items: [GalleryPreview]) {
        if page == 0, !items.isEmpty {
            previewsPerPage = items.count
        } else if page > 0, let start = items.first?.position, start > 0, start.isMultiple(of: page) {
            previewsPerPage = start / page
        }
    }

    /// 跳到指定页（从 0 开始），使在途分页失效并丢弃旧范围
    @discardableResult
    func jump(to page: Int, _ app: AppModel) async -> Bool {
        generation += 1
        let gen = generation
        isLoading = true
        loadingPrevious = false
        defer { if gen == generation { isLoading = false } }
        do {
            let r = try await fetch(page, app)
            guard gen == generation else { return false }
            if r.previewPages > 0 { totalPages = r.previewPages }
            isLarge = r.isLarge
            rememberCapacity(page: page, items: r.items)
            pages = [page: r.items]
            firstPage = page
            lastPage = page
            error = nil
            return true
        } catch {
            guard gen == generation else { return false }
            if !GalleryDetailModel.isCancellation(error) { app.toast.error(error) }
            return false
        }
    }

    /// 按画廊真实页码（从 0 开始）跳转并定位到对应缩略图；返回最终应滚动到的 position
    func jumpToImage(position: Int, _ app: AppModel) async -> Int? {
        guard position >= 0 else { return nil }
        // 新请求即使直接命中，也要使先前仍在等待响应的跳页失效。
        if items.contains(where: { $0.position == position }) {
            generation += 1
            isLoading = false
            loadingPrevious = false
            return position
        }
        var attempted = Set<Int>()
        // 第一次估算不准时，使用返回页的起始序号修正容量，再试一次。
        for _ in 0..<2 {
            let perPage = previewsPerPage ?? (isLarge ? 20 : 40)
            let page = min(position / max(1, perPage), max(totalPages - 1, 0))
            guard attempted.insert(page).inserted else { break }
            guard await jump(to: page, app) else { return nil }
            if items.contains(where: { $0.position == position }) { return position }
        }
        app.toast.showError("未找到第 \(position + 1) 页，请刷新预览后重试")
        return nil
    }
}

/// 预览跳页表：输入无效时禁用确认，保留输入并就地提示
private struct PreviewJumpSheet: View {
    let title: String
    let maxNumber: Int
    let unit: String
    let onJump: (Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @FocusState private var focused: Bool

    private var trimmed: String { text.trimmingCharacters(in: .whitespaces) }

    private var parsedValue: Int? {
        guard let n = Int(trimmed), (1...max(maxNumber, 1)).contains(n) else { return nil }
        return n
    }

    private var validationError: String? {
        guard !trimmed.isEmpty, parsedValue == nil else { return nil }
        return "请输入 1 到 \(maxNumber) 之间的整数"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("1 - \(maxNumber)", text: $text)
                        .keyboardType(.numberPad)
                        .focused($focused)
                    if let validationError {
                        Text(validationError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                } footer: {
                    Text("共 \(maxNumber) \(unit)")
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .keyboardDoneButton { focused = false }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("跳转") {
                        guard let value = parsedValue else { return }
                        focused = false
                        dismiss()
                        onJump(value)
                    }
                    .disabled(parsedValue == nil)
                }
            }
        }
        .presentationDetents([.height(230), .medium])
        .onAppear { focused = true }
    }
}
