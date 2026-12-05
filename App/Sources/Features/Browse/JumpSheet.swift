import SwiftUI
import EhCore

/// 跳页：旧版分页输入页码；新版游标分页按日期（seek）或时间跨度（jump）跳转。
/// 对应 Android `GalleryListScene.showGoToDialog` / `showPageJumpDialog` / `JumpDateSelector`
struct JumpSheet: View {
    @Environment(\.dismiss) private var dismiss
    let vm: GalleryListModel

    private enum Mode: Hashable { case date, span }

    private static let spans: [(param: String, title: String)] = [
        ("1d", "1 天"), ("3d", "3 天"), ("1w", "1 周"), ("2w", "2 周"),
        ("1m", "1 个月"), ("6m", "6 个月"), ("1y", "1 年"), ("2y", "2 年"),
    ]

    @State private var pageText = ""
    @State private var pageError: String?
    @State private var mode: Mode = .date
    @State private var date = Date()
    @State private var span = "1w"
    @FocusState private var pageFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                if vm.isNewStylePaging {
                    newStyleContent
                } else {
                    pageContent
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .keyboardDoneButton { pageFocused = false }
            .navigationTitle("跳转")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("跳转") { go() }
                        .disabled(!canSubmit)
                }
            }
        }
    }

    private var canSubmit: Bool {
        if vm.isNewStylePaging { return true }
        let trimmed = pageText.trimmingCharacters(in: .whitespaces)
        guard let n = Int(trimmed) else { return false }
        return n >= 1 && n <= vm.pages
    }

    // MARK: 页码

    @ViewBuilder
    private var pageContent: some View {
        Section {
            TextField("1 - \(vm.pages == Int.max ? "…" : String(vm.pages))", text: $pageText)
                .keyboardType(.numberPad)
                .focused($pageFocused)
                .onChange(of: pageText) { _, _ in pageError = nil }
                .onAppear { pageFocused = true }
        } header: {
            let range = vm.lastPage > vm.firstPage
                ? "已加载第 \(vm.firstPage + 1)–\(vm.lastPage + 1) 页"
                : "当前第 \(vm.firstPage + 1) 页"
            Text("\(range)，共 \(vm.pages == Int.max ? "?" : String(vm.pages)) 页")
        } footer: {
            if let pageError { Text(pageError).foregroundStyle(.red) }
        }
    }

    // MARK: 日期 / 时间跨度

    @ViewBuilder
    private var newStyleContent: some View {
        Section("快速跳转") {
            HStack(spacing: 10) {
                Button {
                    Task { await vm.refresh() }
                    dismiss()
                } label: {
                    Label("回到最新", systemImage: "arrow.up.to.line")
                        .frame(maxWidth: .infinity, minHeight: 36)
                }
                .buttonStyle(.bordered)
                if vm.canJumpToLast {
                    Button {
                        vm.jumpToLast()
                        dismiss()
                    } label: {
                        Label("跳到最早", systemImage: "arrow.down.to.line")
                            .frame(maxWidth: .infinity, minHeight: 36)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
        }
        Section {
            Picker("方式", selection: $mode) {
                Text("指定日期").tag(Mode.date)
                Text("向后跨越").tag(Mode.span)
            }
            .pickerStyle(.segmented)
        } header: {
            if let count = vm.resultCount, !count.isEmpty {
                Text("约 \(count) 个结果")
            }
        }
        switch mode {
        case .date:
            Section {
                DatePicker("日期", selection: $date, in: ...Date(), displayedComponents: .date)
                    .datePickerStyle(.graphical)
            } footer: {
                Text("显示该日期及更早发布的画廊。")
            }
        case .span:
            Section {
                Picker("跨度", selection: $span) {
                    ForEach(Self.spans, id: \.param) { s in
                        Text(s.title).tag(s.param)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } footer: {
                Text("从当前位置向更早的时间跳过所选时长。")
            }
        }
    }

    private func go() {
        if vm.isNewStylePaging {
            let param: String
            switch mode {
            case .date:
                let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: date)
                param = String(format: "seek=%04d-%02d-%02d", c.year ?? 1970, c.month ?? 1, c.day ?? 1)
            case .span:
                param = "jump=" + span
            }
            vm.jump(appendParam: param)
            dismiss()
        } else {
            guard let n = Int(pageText.trimmingCharacters(in: .whitespaces)) else {
                pageError = "请输入有效的数字"
                return
            }
            guard n >= 1, n <= vm.pages else {
                pageError = "超出范围"
                return
            }
            vm.jump(toPage: n - 1)
            dismiss()
        }
    }
}
