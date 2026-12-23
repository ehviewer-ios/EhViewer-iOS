import SwiftUI
import EhStorage

/// 画廊过滤器。对应 Android `FilterActivity`：标题 / 上传者 / 标签 / 命名空间四类，增删启停
struct FilterSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var lists: [EhFilter.Mode: [Filter]] = [:]
    @State private var showAdd = false

    var body: some View {
        Group {
            if lists.values.allSatisfy(\.isEmpty) {
                EmptyStateView(
                    title: "没有过滤规则",
                    systemImage: "line.3.horizontal.decrease.circle",
                    message: "匹配规则的画廊不会出现在列表中。可轻点右上角“+”或在画廊详情的标签菜单中快速添加。"
                )
            } else {
                List {
                    ForEach(EhFilter.Mode.allCases, id: \.self) { mode in
                        if let items = lists[mode], !items.isEmpty {
                            Section(mode.title) {
                                ForEach(items) { f in
                                    Toggle(isOn: Binding(get: { f.isEnabled }, set: { _ in toggle(f) })) {
                                        Text(f.text ?? "")
                                            .foregroundStyle(f.isEnabled ? .primary : .secondary)
                                    }
                                    .contextMenu {
                                        if let text = f.text, !text.isEmpty {
                                            Button {
                                                UIPasteboard.general.string = text
                                                model.toast.show("已复制规则", systemImage: "doc.on.doc")
                                            } label: {
                                                Label("复制规则", systemImage: "doc.on.doc")
                                            }
                                        }
                                        Section {
                                            Button(role: .destructive) { delete(f) } label: {
                                                Label("删除", systemImage: "trash")
                                            }
                                        }
                                    }
                                }
                                .onDelete { idx in
                                    for i in idx { delete(items[i]) }
                                }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("过滤器")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { showAdd = true } label: { Label("添加过滤器", systemImage: "plus") }
            }
        }
        .sheet(isPresented: $showAdd) {
            AddFilterSheet { mode, text in add(mode: mode, text: text) }
        }
        .onChange(of: model.router.dismissSheetsTick) { _, _ in
            showAdd = false
        }
        .onAppear(perform: reload)
    }

    private func reload() {
        let f = model.filter
        lists = [
            .title: f.titleFilterList,
            .uploader: f.uploaderFilterList,
            .tag: f.tagFilterList,
            .tagNamespace: f.tagNamespaceFilterList,
        ]
    }

    /// 返回错误信息；nil 表示添加成功
    private func add(mode: EhFilter.Mode, text: String) -> String? {
        let exists = (lists[mode] ?? []).contains {
            mode == .uploader ? $0.text == text : $0.text == text.lowercased()
        }
        guard !exists else {
            return "相同过滤规则已存在。"
        }
        do {
            try model.filter.addFilter(Filter(mode: mode.rawValue, text: text))
            reload()
            Haptics.success()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func toggle(_ f: Filter) {
        do {
            try model.filter.triggerFilter(f)
            reload()
        } catch {
            model.toast.error(error)
        }
    }

    private func delete(_ f: Filter) {
        do {
            try model.filter.deleteFilter(f)
            reload()
            Haptics.success()
        } catch {
            model.toast.error(error)
        }
    }
}

private struct AddFilterSheet: View {
    let onAdd: (EhFilter.Mode, String) -> String?
    @Environment(\.dismiss) private var dismiss
    @State private var mode: EhFilter.Mode = .title
    @State private var text = ""
    @State private var error: String?
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("类型", selection: $mode) {
                        ForEach(EhFilter.Mode.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .onChange(of: mode) { _, _ in error = nil }
                    TextField(mode.placeholder, text: $text)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focused)
                        .submitLabel(.done)
                        .onChange(of: text) { _, _ in error = nil }
                        .onSubmit(save)
                } footer: {
                    if let error {
                        Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("添加过滤规则")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("添加", action: save).disabled(trimmed.isEmpty)
                }
            }
            .onAppear { focused = true }
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(!trimmed.isEmpty)
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func save() {
        guard !trimmed.isEmpty else { return }
        if let err = onAdd(mode, trimmed) {
            error = err
            Haptics.error()
        } else {
            dismiss()
        }
    }
}

/// 评论黑名单。对应 Android `BlackListActivity`
struct BlackListSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var items: [BlackList] = []
    @State private var showAdd = false

    var body: some View {
        Group {
            if items.isEmpty {
                EmptyStateView(
                    title: "黑名单为空",
                    systemImage: "person.crop.circle.badge.checkmark",
                    message: "黑名单中用户的评论将被隐藏。可轻点右上角“+”或在评论菜单中把用户加入黑名单。"
                )
            } else {
                List {
                    ForEach(items) { b in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(b.badgayname ?? "").font(.body.weight(.medium))
                            if let reason = b.angrywith ?? b.reason, !reason.isEmpty {
                                Text(reason).font(.footnote).foregroundStyle(.secondary).lineLimit(3)
                            }
                            if let t = b.add_time {
                                Text(t).font(.caption2).foregroundStyle(.tertiary)
                            }
                        }
                    }
                    .onDelete { idx in
                        for i in idx { remove(items[i]) }
                    }
                }
            }
        }
        .navigationTitle("评论黑名单")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { showAdd = true } label: { Label("加入黑名单", systemImage: "plus") }
            }
        }
        .sheet(isPresented: $showAdd) {
            AddBlackListSheet { name, reason in add(name: name, reason: reason) }
        }
        .onChange(of: model.router.dismissSheetsTick) { _, _ in
            showAdd = false
        }
        .onAppear(perform: reload)
    }

    private func reload() {
        items = ((try? model.database.allBlackList()) ?? []).reversed()
    }

    private func add(name: String, reason: String) -> String? {
        if model.filter.isBlacklisted(name) {
            return "该用户已在黑名单中。"
        }
        do {
            try model.filter.addToBlackList(BlackList.fromComment(user: name, comment: reason.isEmpty ? nil : reason))
            reload()
            Haptics.success()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func remove(_ b: BlackList) {
        do {
            try model.filter.removeFromBlackList(b)
            reload()
            Haptics.success()
        } catch {
            model.toast.error(error)
        }
    }
}

private struct AddBlackListSheet: View {
    let onAdd: (String, String) -> String?
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var reason = ""
    @State private var error: String?
    @FocusState private var focus: Field?

    private enum Field { case name, reason }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedReason: String { reason.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("用户名", text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focus, equals: .name)
                        .submitLabel(.next)
                        .onChange(of: name) { _, _ in error = nil }
                        .onSubmit { focus = .reason }
                    TextField("备注（可选）", text: $reason)
                        .focused($focus, equals: .reason)
                        .submitLabel(.done)
                        .onSubmit(save)
                } footer: {
                    if let error {
                        Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                    } else {
                        Text("此用户的评论将被隐藏。")
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("加入黑名单")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("添加", action: save).disabled(trimmedName.isEmpty)
                }
            }
            .onAppear { focus = .name }
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(!trimmedName.isEmpty)
    }

    private func save() {
        guard !trimmedName.isEmpty else { return }
        if let err = onAdd(trimmedName, trimmedReason) {
            error = err
            Haptics.error()
        } else {
            dismiss()
        }
    }
}
