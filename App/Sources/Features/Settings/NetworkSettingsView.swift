import SwiftUI
import EhNetwork
import EhStorage

/// 网络设置（Android 高级设置中的网络相关项）。修改后 `settingsDidChange(network: true)` 重建网络配置
struct NetworkSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var proxyHost = ""
    @State private var proxyPort = ""
    @State private var proxyError: String?
    @State private var loaded = false
    @FocusState private var proxyFocus: ProxyField?

    private enum ProxyField { case host, port }

    var body: some View {
        Form {
            Section {
                Toggle("域前置", isOn: networkBinding(\.domainFronting))
            } footer: {
                Text("直连站点 IP 以绕过部分网络阻断（域前置）。使用 VPN 或显式代理时自动停用。")
            }

            Section {
                Toggle("内置 hosts（E-Hentai）", isOn: networkBinding(\.builtInHosts))
                Toggle("内置 hosts（ExHentai）", isOn: networkBinding(\.builtExHosts))
                NavigationLink {
                    CustomHostsView()
                } label: {
                    let _ = model.settingsRevision
                    LabeledContent("自定义 hosts") { Text("\(CustomHostsStore.load().count) 条") }
                }
                Toggle("DNS over HTTPS", isOn: networkBinding(\.doH))
            } header: {
                Text("域名解析")
            } footer: {
                Text("解析顺序：自定义 hosts → 内置 hosts → DoH / 系统 DNS。")
            }

            proxySection
        }
        .scrollDismissesKeyboard(.interactively)
        .keyboardDoneButton { proxyFocus = nil }
        .navigationTitle("网络")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            guard !loaded else { return }
            loaded = true
            proxyHost = model.settings.proxyIp ?? ""
            let p = model.settings.proxyPort
            proxyPort = p > 0 ? String(p) : ""
        }
    }

    /// 网络相关设置：保存后重建网络配置（已包含自定义 hosts）
    private func networkBinding<T>(_ keyPath: ReferenceWritableKeyPath<EhSettings, T>) -> Binding<T> {
        model.binding(keyPath, network: true)
    }

    // MARK: 代理

    @ViewBuilder private var proxySection: some View {
        let type = model.setting(\.proxyType)
        Section {
            Picker("代理", selection: networkBinding(\.proxyType)) {
                ForEach(EhSettings.ProxyType.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            if type == .http || type == .socks {
                TextField("地址", text: $proxyHost)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .focused($proxyFocus, equals: .host)
                    .submitLabel(.next)
                    .onSubmit { proxyFocus = .port }
                    .onChange(of: proxyHost) { _, _ in proxyError = nil }
                TextField("端口", text: $proxyPort)
                    .keyboardType(.numberPad)
                    .focused($proxyFocus, equals: .port)
                    .onChange(of: proxyPort) { _, _ in proxyError = nil }
                Button("保存代理设置") { saveProxy() }
                    .disabled(!proxyChanged)
            }
        } header: {
            Text("代理")
        } footer: {
            if let proxyError, type == .http || type == .socks {
                Label(proxyError, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red)
            } else if type == .http || type == .socks {
                Text("填写代理主机地址与端口（1–65535）并点保存生效；使用显式代理时会自动停用域前置。")
            } else {
                Text("“系统代理”跟随 iOS 设置中的 Wi-Fi 代理与 VPN 配置；“直连”忽略系统代理直接连接。")
            }
        }
    }

    private var proxyChanged: Bool {
        _ = model.setting(\.proxyIp)
        let p = model.settings.proxyPort
        return proxyHost != (model.settings.proxyIp ?? "") || proxyPort != (p > 0 ? String(p) : "")
    }

    private func saveProxy() {
        let host = proxyHost.trimmingCharacters(in: .whitespaces)
        let portText = proxyPort.trimmingCharacters(in: .whitespaces)
        if host.isEmpty && portText.isEmpty {
            proxyError = nil
            proxyFocus = nil
            model.settings.proxyIp = nil
            model.settings.proxyPort = -1
            model.settingsDidChange(network: true)
            Haptics.success()
            model.toast.show("已清除代理配置", systemImage: "checkmark.circle")
            return
        }
        if host.isEmpty {
            proxyError = "请输入代理地址"
            Haptics.error()
            return
        }
        guard let port = Int(portText), (1...65535).contains(port) else {
            proxyError = "端口应为 1–65535 之间的整数"
            Haptics.error()
            return
        }
        proxyError = nil
        proxyFocus = nil
        proxyHost = host
        proxyPort = String(port)
        model.settings.proxyIp = host
        model.settings.proxyPort = port
        model.settingsDidChange(network: true)
        Haptics.success()
        model.toast.show("代理设置已保存", systemImage: "checkmark.circle")
    }
}

/// 自定义 hosts 编辑。对应 Android `HostsActivity`
struct CustomHostsView: View {
    @Environment(AppModel.self) private var model
    @State private var hosts: [CustomHost] = []
    @State private var editing: CustomHost?
    @State private var adding = false

    var body: some View {
        Group {
            if hosts.isEmpty {
                EmptyStateView(
                    title: "暂无自定义 hosts",
                    systemImage: "network",
                    message: "轻点右上角的“+”添加域名与 IP 映射，自定义 hosts 优先于内置 hosts 与 DNS。"
                )
            } else {
                List {
                    Section {
                        ForEach(hosts) { h in
                            Button {
                                editing = h
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(h.host).foregroundStyle(.primary)
                                    Text(h.ips.joined(separator: ", "))
                                        .font(.footnote.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .onDelete { idx in
                            hosts.remove(atOffsets: idx)
                            persist()
                            Haptics.success()
                        }
                    } footer: {
                        Text("自定义 hosts 优先于内置 hosts 与 DNS。")
                    }
                }
            }
        }
        .navigationTitle("自定义 hosts")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { adding = true } label: { Label("添加", systemImage: "plus") }
            }
        }
        .sheet(isPresented: $adding) {
            HostEditSheet(original: nil, existingHosts: Set(hosts.map(\.host))) { upsert($0, replacing: nil) }
        }
        .sheet(item: $editing) { h in
            HostEditSheet(original: h, existingHosts: Set(hosts.map(\.host))) { upsert($0, replacing: h) }
        }
        .onChange(of: model.router.dismissSheetsTick) { _, _ in
            adding = false
            editing = nil
        }
        .onAppear { hosts = CustomHostsStore.load() }
    }

    private func upsert(_ h: CustomHost, replacing old: CustomHost?) {
        if let old { hosts.removeAll { $0.host == old.host } }
        if let i = hosts.firstIndex(where: { $0.host == h.host }) {
            hosts[i] = h
        } else {
            hosts.append(h)
        }
        persist()
    }

    private func persist() {
        CustomHostsStore.save(hosts)
        CustomHostsStore.apply(to: model)
    }
}

private struct HostEditSheet: View {
    let original: CustomHost?
    let existingHosts: Set<String>
    let onSave: (CustomHost) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var host = ""
    @State private var ips = ""
    @State private var error: String?
    @State private var pendingOverwrite: CustomHost?

    private var canSave: Bool {
        !host.trimmingCharacters(in: .whitespaces).isEmpty && !ips.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("域名，如 e-hentai.org", text: $host)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .onChange(of: host) { _, _ in error = nil }
                    TextField("IP，多个用逗号分隔", text: $ips, axis: .vertical)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.numbersAndPunctuation)
                        .onChange(of: ips) { _, _ in error = nil }
                } footer: {
                    if let error {
                        Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(original == nil ? "添加 hosts" : "编辑 hosts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(!canSave)
                }
            }
            .alert(
                "覆盖已有记录？",
                isPresented: Binding(get: { pendingOverwrite != nil }, set: { if !$0 { pendingOverwrite = nil } })
            ) {
                Button("覆盖", role: .destructive) {
                    if let target = pendingOverwrite {
                        onSave(target)
                        dismiss()
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                if let target = pendingOverwrite {
                    Text("域名“\(target.host)”已存在，保存将替换原有 IP 映射。")
                }
            }
            .onAppear {
                if let original {
                    host = original.host
                    ips = original.ips.joined(separator: ", ")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(canSave)
    }

    private func save() {
        guard let h = CustomHostsStore.normalizeHost(host) else {
            error = "无效的域名"
            Haptics.error()
            return
        }
        guard let list = CustomHostsStore.parseIPs(ips) else {
            error = "无效的 IP 地址"
            Haptics.error()
            return
        }
        let item = CustomHost(host: h, ips: list)
        if existingHosts.contains(h), original?.host != h {
            pendingOverwrite = item
            return
        }
        onSave(item)
        dismiss()
    }
}
