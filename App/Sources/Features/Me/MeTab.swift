import SwiftUI
import EhCore
import EhNetwork

/// “我的”标签页：账号、额度、站点、My Tags、设置入口、Wi-Fi 互传、关于
struct MeTab: View {
    @Environment(AppModel.self) private var model
    @State private var path = NavigationPath()
    @State private var showSignIn = false
    @State private var limits = LimitsState()

    var body: some View {
        NavigationStack(path: $path) {
            List {
                accountSection
                if model.isSignedIn && model.setting(\.showEhLimits) {
                    LimitsSection(state: limits)
                }
                siteSection
                if model.isSignedIn { accountFeatureSection }
                settingsSection
                otherSection
            }
            .navigationTitle("我的")
            .refreshable { await refresh() }
            .withAppRoutes()
        }
        .navigate(appendingTo: $path)
        .popToRoot(for: .me, path: $path)
        .onChange(of: model.router.dismissSheetsTick) { _, _ in
            showSignIn = false
        }
        .sheet(isPresented: $showSignIn) { SignInSheet() }
        .task(id: "\(model.accountSession)-\(model.isSignedIn)-\(model.setting(\.showEhLimits))") {
            limits.resetForAccountChange(session: model.accountSession)
            if model.isSignedIn {
                if model.displayName == nil { _ = await model.fetchProfile() }
                if model.setting(\.showEhLimits) { await limits.load(model: model) }
            }
        }
    }

    private func refresh() async {
        guard model.isSignedIn else { return }
        await model.fetchProfile()
        if model.setting(\.showEhLimits) { await limits.load(model: model) }
    }

    // MARK: 账号卡片

    @ViewBuilder private var accountSection: some View {
        Section {
            if model.isSignedIn {
                NavigationLink {
                    AccountView()
                } label: {
                    accountCard(title: model.displayName ?? "已登录", subtitle: model.site.title)
                }
                .accessibilityHint("查看账号与身份 Cookie、退出登录")
            } else {
                Button {
                    showSignIn = true
                } label: {
                    accountCard(title: "登录", subtitle: "登录后可使用收藏、订阅、ExHentai 等功能", tinted: true)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func accountCard(title: String, subtitle: String, tinted: Bool = false) -> some View {
        HStack(spacing: 14) {
            AccountAvatar(size: 60)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(tinted ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    // MARK: 站点

    private var sitePickerBinding: Binding<EhSite> {
        Binding(
            get: { model.site },
            set: { newSite in
                if newSite == .ex && !model.isSignedIn {
                    showSignIn = true
                    return
                }
                model.siteBinding.wrappedValue = newSite
            }
        )
    }

    @ViewBuilder private var siteSection: some View {
        Section {
            Picker("站点", selection: sitePickerBinding) {
                ForEach(EhSite.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
        } header: {
            Text("站点")
        } footer: {
            if !model.isSignedIn {
                Text("切换到 ExHentai 需要登录且账号拥有访问权限。")
            }
        }
    }

    // MARK: 账号功能

    @ViewBuilder private var accountFeatureSection: some View {
        Section {
            NavigationLink(value: Route.myTags) {
                SettingsIconLabel(title: "我的标签", systemImage: "tag", tint: .pink)
            }
            NavigationLink(value: Route.watched) {
                SettingsIconLabel(title: "订阅", systemImage: "eye", tint: .purple)
            }
        }
    }

    // MARK: 设置

    @ViewBuilder private var settingsSection: some View {
        Section("设置") {
            ForEach([SettingsPage.eh, .appearance, .read, .download, .network, .privacy, .filter, .blackList, .advanced], id: \.self) { page in
                settingsLink(page)
            }
        }
    }

    private func settingsLink(_ page: SettingsPage) -> some View {
        NavigationLink(value: Route.settings(page)) {
            SettingsIconLabel(title: page.title, systemImage: page.systemImage, tint: page.tint)
        }
    }

    @ViewBuilder private var otherSection: some View {
        Section {
            NavigationLink(value: Route.transfer) {
                LabeledContent {
                    if let status = TransferViewModel.shared.activeSummary { Text(status) }
                } label: {
                    SettingsIconLabel(title: "Wi-Fi 互传", systemImage: "wifi", tint: .cyan)
                }
            }
            settingsLink(.about)
        }
    }
}

// MARK: - 额度

/// 图片额度（home.php）。对应 Android `LimitsCountView`
@MainActor @Observable
final class LimitsState {
    var detail: HomeDetail?
    var error: String?
    var loading = false
    var resetting = false
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var loadedSession: UUID?

    func resetForAccountChange(session: UUID) {
        guard loadedSession != session else { return }
        loadedSession = session
        generation += 1
        detail = nil
        error = nil
        loading = false
        resetting = false
    }

    func load(model: AppModel) async {
        guard model.isSignedIn, !loading else { return }
        generation += 1
        let gen = generation
        let session = model.accountSession
        let memberID = model.cookieStore.identityCookies().memberId
        loadedSession = session
        loading = true
        defer { if gen == generation { loading = false } }
        do {
            let result = try await model.api.getHomeDetail()
            guard gen == generation, model.isCurrentSession(session, memberID: memberID) else { return }
            detail = result
            error = nil
        } catch {
            guard gen == generation, model.isCurrentSession(session, memberID: memberID) else { return }
            if error is CancellationError || (error as? EhError) == .cancelled { return }
            self.error = error.localizedDescription
        }
    }

    func reset(model: AppModel) async {
        guard model.isSignedIn, !resetting else { return }
        let gen = generation
        let session = model.accountSession
        let memberID = model.cookieStore.identityCookies().memberId
        resetting = true
        defer { if gen == generation { resetting = false } }
        do {
            let result = try await model.api.resetLimit()
            guard gen == generation, model.isCurrentSession(session, memberID: memberID) else { return }
            detail = result
            error = nil
            DownloadNotifier.shared.quotaDidReset()
            model.toast.show("额度已重置", systemImage: "checkmark.circle")
        } catch {
            guard gen == generation, model.isCurrentSession(session, memberID: memberID) else { return }
            if error is CancellationError || (error as? EhError) == .cancelled { return }
            model.toast.error(error)
        }
    }
}

private struct LimitsSection: View {
    @Environment(AppModel.self) private var model
    let state: LimitsState
    @State private var confirmReset = false
    @State private var expanded = false

    var body: some View {
        Section {
            if let d = state.detail {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("图片额度").font(.subheadline)
                        Spacer()
                        Text(d.imageLimitsText(baseLimitsText: "IP 基础额度"))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(color(d))
                    }
                    if d.total > 0 {
                        ProgressView(value: Double(min(d.used, d.total)), total: Double(d.total))
                            .tint(color(d))
                            .accessibilityHidden(true)
                    }
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .combine)

                if d.total > 0 {
                    Button {
                        confirmReset = true
                    } label: {
                        HStack {
                            Text("重置额度")
                            Spacer()
                            if state.resetting {
                                ProgressView()
                            } else {
                                Text(normalizedGP(d.resetCostText)).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .disabled(state.resetting || (d.resetCost == 0 && d.used == 0))
                }

                DisclosureGroup("额度与统计", isExpanded: $expanded) {
                    LabeledContent("画廊访问", value: normalizedGP(d.fromGalleryVisitsText))
                    LabeledContent("种子完成", value: normalizedGP(d.fromTorrentCompletionsText))
                    LabeledContent("归档下载", value: normalizedGP(d.fromArchiveDownloadsText))
                    LabeledContent("Hentai@Home", value: normalizedGP(d.fromHentaiAtHomeText))
                    LabeledContent("当前管理力", value: d.currentModerationPowerText)
                }
            } else if let error = state.error {
                HStack {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("重试") { Task { await state.load(model: model) } }
                }
                .frame(minHeight: 44)
            } else {
                HStack { Spacer(); ProgressView(); Spacer() }
                    .frame(minHeight: 44)
            }
        } header: {
            HStack {
                Text("额度")
                Spacer()
                if state.loading && state.detail != nil { ProgressView().controlSize(.mini) }
            }
        }
        .confirmationDialog("重置图片额度？", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("重置（\(normalizedGP(state.detail?.resetCostText ?? ""))）", role: .destructive) {
                Task { await state.reset(model: model) }
            }
        } message: {
            if let d = state.detail, d.total > 0 {
                Text("当前已用 \(d.used) / \(d.total)，重置将消耗 GP 或 Credits 将已用额度清零。")
            } else {
                Text("将消耗 GP 或 Credits 把已用额度清零。")
            }
        }
    }

    private func normalizedGP(_ text: String) -> String {
        text.replacingOccurrences(of: "Gp", with: "GP")
    }

    private func color(_ d: HomeDetail) -> Color {
        guard d.total > 0 else { return .secondary }
        let r = Double(d.used) / Double(d.total)
        return r >= 0.9 ? .red : r >= 0.7 ? .orange : .green
    }
}
