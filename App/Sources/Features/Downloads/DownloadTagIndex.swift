import SwiftUI
import EhCore
import EhStorage
import EhNetwork
import EhSpider

/// 下载画廊的标签，用于下载列表的标签搜索与建议。
/// 标签存于 `Gallery_Tags`（与 Android 相同）：打开详情页时写入完整标签（对应 `GalleryDetailTagsSyncTask`），
/// 下载列表中缺少的通过 gdata 分批补齐（每批 25 个）。
@MainActor @Observable
final class DownloadTagIndex {
    /// gid -> 带命名空间的标签（只含下载列表中的画廊）
    private(set) var tagsByGid: [Int64: [String]] = [:]
    /// 建议的候选：下载中出现过的标签与出现次数。标签变化后重建
    @ObservationIgnored private var candidates: [Candidate]?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    private(set) var revision = 0
    /// 本次运行中已尝试补齐的画廊（失败的不重复请求）
    @ObservationIgnored private var attempted: Set<Int64> = []
    @ObservationIgnored private var backfillTask: Task<Void, Never>?
    @ObservationIgnored private var needsRefreshAfterBackfill = false
    @ObservationIgnored private let database: EhDatabase
    /// 标签入库后回调（用于把最新标签同步写入本地伴生元数据）
    @ObservationIgnored var onTagsSaved: (([Int64]) -> Void)?

    struct Candidate: Sendable {
        let namespace: String
        let name: String
        let count: Int
    }

    init(database: EhDatabase) {
        self.database = database
    }

    func tags(for gid: Int64) -> [String] { tagsByGid[gid] ?? [] }

    /// 读取下载画廊的标签，缺少的在后台通过 gdata 补齐。下载列表出现、下载项增减时调用
    func refresh(_ model: AppModel) {
        refreshTask?.cancel()
        let infos = model.downloads.infos
        let db = database
        let cached = tagsByGid
        refreshTask = Task { [weak self, weak model] in
            let (stale, loaded) = await Task.detached(priority: .utility) {
                let stale = cached.keys.filter { infos[$0] == nil }
                let unknown = infos.keys.filter { cached[$0] == nil }
                let rows = (try? db.galleryTags(gids: unknown)) ?? []
                return (stale, rows.map { ($0.gid, $0.namespacedTags) })
            }.value
            guard !Task.isCancelled, let self, let model else { return }
            var changed = false
            for gid in stale where !model.downloads.containDownloadInfo(gid) {
                tagsByGid.removeValue(forKey: gid)
                attempted.remove(gid)
                changed = true
            }
            for (gid, tags) in loaded where tagsByGid[gid] == nil && model.downloads.containDownloadInfo(gid) {
                tagsByGid[gid] = tags
                changed = true
            }
            if changed { candidates = nil; revision &+= 1 }
            let missing = infos.values.filter { info in
                guard !DownloadDisplay.isLocal(info), !(info.token ?? "").isEmpty,
                      !self.attempted.contains(info.gid),
                      model.downloads.containDownloadInfo(info.gid) else { return false }
                return self.tagsByGid[info.gid] == nil || DownloadManager.hasIncompleteMetadata(info)
            }
            backfill(missing, model: model)
        }
    }

    /// 详情页加载后调用：保存完整标签。`isDownloaded` 时同时更新索引并同步落盘伴生元数据
    func record(gid: Int64, groups: [GalleryTagGroup], isDownloaded: Bool) {
        guard !groups.isEmpty else { return }
        let row = GalleryTags(gid: gid, groups: groups)
        let db = database
        if isDownloaded { apply([row]) }
        Task { [weak self] in
            await Task.detached(priority: .utility) { try? db.saveGalleryTags(row) }.value
            if isDownloaded {
                self?.onTagsSaved?([gid])
            }
        }
    }

    private func apply(_ rows: [GalleryTags]) {
        guard !rows.isEmpty else { return }
        for row in rows { tagsByGid[row.gid] = row.namespacedTags }
        candidates = nil
        revision &+= 1
    }

    private func backfill(_ infos: [DownloadInfo], model: AppModel) {
        guard !infos.isEmpty else { return }
        if backfillTask != nil {
            needsRefreshAfterBackfill = true
            return
        }
        let targets = infos.map { GalleryInfo(gid: $0.gid, token: $0.token ?? "") }
        attempted.formUnion(targets.map(\.gid))
        let api = model.api
        let referer = model.site.referer
        let db = database
        backfillTask = Task { [weak self, weak model] in
            var start = 0
            while start < targets.count, !Task.isCancelled {
                let end = min(start + EhAPI.maxGdataRequestSize, targets.count)
                let filled = await api.fillGalleryListByApiBestEffort(Array(targets[start..<end]), referer: referer)
                let populated = filled.filter { DownloadManager.hasPopulatedMetadata($0) }
                let rows = populated.compactMap { gi -> GalleryTags? in
                    guard let tags = gi.simpleTags, !tags.isEmpty else { return nil }
                    return GalleryTags(gid: gi.gid, namespacedTags: tags)
                }
                await Task.detached(priority: .utility) { for row in rows { try? db.saveGalleryTags(row) } }.value
                guard !Task.isCancelled, let self, let model else { break }
                var repairedGids: [Int64] = []
                for gi in populated where model.downloads.containDownloadInfo(gi.gid) {
                    if model.downloads.repairMetadataIfNeeded(from: gi) {
                        repairedGids.append(gi.gid)
                    }
                }
                let activeRows = rows.filter { model.downloads.containDownloadInfo($0.gid) }
                self.apply(activeRows)
                let sidecarGids = Array(Set(activeRows.map(\.gid) + repairedGids))
                if !sidecarGids.isEmpty { self.onTagsSaved?(sidecarGids) }
                if !repairedGids.isEmpty { model.syncDownloadThumbnails(for: repairedGids) }
                start = end
                if start < targets.count { try? await Task.sleep(for: .milliseconds(500)) }
            }
            guard let self else { return }
            self.backfillTask = nil
            if self.needsRefreshAfterBackfill, let model {
                self.needsRefreshAfterBackfill = false
                self.refresh(model)
            }
        }
    }

    // MARK: 建议

    private nonisolated static func makeCandidates(_ tagsByGid: [Int64: [String]]) -> [Candidate] {
        var counts: [String: Int] = [:]
        for tags in tagsByGid.values {
            for tag in Set(tags) { counts[tag, default: 0] += 1 }
        }
        let list = counts.map { tag, count -> Candidate in
            let colon = tag.firstIndex(of: ":") ?? tag.startIndex
            let namespace = colon == tag.startIndex ? "misc" : String(tag[..<colon])
            let name = colon == tag.startIndex ? tag : String(tag[tag.index(after: colon)...])
            return Candidate(namespace: namespace, name: name, count: count)
        }
        return list
    }

    /// 下载中出现过、英文名或中文翻译包含关键字的标签：前缀匹配优先，其次按出现次数
    func suggestions(for keyword: String, translation: TagTranslation?) async -> [DownloadTagSuggestion] {
        let k = keyword.trimmingCharacters(in: .whitespaces)
        guard !k.isEmpty else { return [] }
        let list: [Candidate]
        if let candidates { list = candidates }
        else {
            let snapshot = tagsByGid
            let version = revision
            list = await Task.detached(priority: .utility) { Self.makeCandidates(snapshot) }.value
            guard version == revision, !Task.isCancelled else { return [] }
            candidates = list
        }
        return await Task.detached(priority: .userInitiated) {
            Self.match(k, in: list, translation: translation)
        }.value
    }

    nonisolated static func match(_ keyword: String, in candidates: [Candidate], translation: TagTranslation?,
                                  limit: Int = 30) -> [DownloadTagSuggestion] {
        let k = keyword.lowercased()
        var ranked: [(DownloadTagSuggestion, Bool)] = []
        for c in candidates {
            let prefix = TagTranslation.namespaceToPrefixMap[c.namespace] ?? ""
            let zh = translation?.getTranslation(prefix + c.name)
            let lowerName = c.name.lowercased()
            let lowerZh = zh?.lowercased()
            let nameHit = lowerName.contains(k)
            let zhHit = lowerZh?.contains(k) ?? false
            guard nameHit || zhHit else { continue }
            let starts = lowerName.hasPrefix(k) || (lowerZh?.hasPrefix(k) ?? false)
            let s = DownloadTagSuggestion(tag: "\(c.namespace):\(c.name)", translation: zh,
                                          namespaceTranslation: translation?.getTranslation("n:" + c.namespace),
                                          count: c.count)
            ranked.append((s, starts))
        }
        ranked.sort { a, b in
            if a.1 != b.1 { return a.1 }
            if a.0.count != b.0.count { return a.0.count > b.0.count }
            return a.0.tag < b.0.tag
        }
        return ranked.prefix(limit).map(\.0)
    }
}

struct DownloadTagSuggestion: Identifiable, Sendable, Hashable {
    /// 带命名空间的标签，如 `female:big breasts`
    let tag: String
    let translation: String?
    let namespaceTranslation: String?
    /// 下载中带有此标签的画廊数
    let count: Int

    var id: String { tag }
}

/// 下载列表的紧凑横向标签建议条（固定在搜索框下方，不遮挡下方实时过滤结果）：点按填入搜索框
struct DownloadTagSuggestionList: View {
    let suggestions: [DownloadTagSuggestion]
    var onFill: (DownloadTagSuggestion) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(suggestions) { s in
                        Button {
                            onFill(s)
                        } label: {
                            HStack(spacing: 4) {
                                Text(s.translation ?? s.tag)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.primary)
                                Text("\(s.count)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color(.secondarySystemGroupedBackground), in: Capsule())
                            .overlay(Capsule().strokeBorder(.quaternary, lineWidth: 0.5))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(s.translation.map { "\($0)，\(s.tag)，\(s.count) 个画廊" } ?? "\(s.tag)，\(s.count) 个画廊")
                        .accessibilityHint("填入搜索框")
                        .accessibilityIdentifier("download-tag-suggestion")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            Divider()
        }
        .background(.bar)
    }
}
