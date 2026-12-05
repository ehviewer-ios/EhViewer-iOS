import Foundation

/// 画廊伴生元数据（`eh-metadata.json`）。
///
/// 与 `ComicInfo.xml` 配套落盘于画廊目录和导出的 `.cbz` 中：
/// - `tags` 保存原始英文带命名空间的分组标签（用于 EhViewer 无损恢复与本地搜索）；
/// - `tagsZh` / `tagsZhList` 另存中文翻译标签（便于脱离 App 后检索与脚本管理）。
public struct GallerySidecarMetadata: Codable, Sendable, Hashable {
    public static let filename = "eh-metadata.json"
    public static let currentSchemaVersion = 1

    /// 规范的命名空间展示顺序
    public static let orderedNamespaces: [String] = [
        "language", "parody", "character", "group", "artist", "cosplayer",
        "female", "male", "mixed", "other", "location", "reclass", "misc", "rows",
    ]

    public var schemaVersion: Int
    public var gid: Int64
    public var token: String
    public var title: String?
    public var titleJpn: String?
    public var category: Int
    public var categoryName: String
    public var posted: String?
    public var uploader: String?
    public var rating: Float
    public var pages: Int
    public var simpleLanguage: String?
    public var downloadLabel: String?
    public var downloadTime: Int64
    public var site: String?
    public var web: String?
    /// 原始英文标签，按英文命名空间分组（如 `"female": ["big breasts"]`）
    public var tags: [String: [String]]
    /// 中文翻译标签，按中文命名空间分组（如 `"女性": ["巨乳"]`）
    public var tagsZh: [String: [String]]?
    /// 扁平中文带命名空间标签（如 `["女性:巨乳"]`）
    public var tagsZhList: [String]?

    public init(
        schemaVersion: Int = GallerySidecarMetadata.currentSchemaVersion,
        gid: Int64,
        token: String,
        title: String? = nil,
        titleJpn: String? = nil,
        category: Int = EhCategory.unknown.rawValue,
        categoryName: String? = nil,
        posted: String? = nil,
        uploader: String? = nil,
        rating: Float = 0,
        pages: Int = 0,
        simpleLanguage: String? = nil,
        downloadLabel: String? = nil,
        downloadTime: Int64 = 0,
        site: String? = nil,
        web: String? = nil,
        tags: [String: [String]] = [:],
        tagsZh: [String: [String]]? = nil,
        tagsZhList: [String]? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.gid = gid
        self.token = token
        self.title = title
        self.titleJpn = titleJpn
        self.category = category
        self.categoryName = categoryName ?? Self.englishCategoryName(EhCategory(rawValue: category))
        self.posted = posted
        self.uploader = uploader
        self.rating = rating
        self.pages = pages
        self.simpleLanguage = simpleLanguage
        self.downloadLabel = downloadLabel
        self.downloadTime = downloadTime
        self.site = site
        self.web = web
        self.tags = tags
        self.tagsZh = tagsZh
        self.tagsZhList = tagsZhList
    }

    /// 由 `GalleryInfo`、下载信息与带命名空间的英文标签构造伴生元数据
    public init(
        info: GalleryInfo,
        pages: Int,
        downloadLabel: String?,
        downloadTime: Int64,
        namespacedTags: [String],
        site: EhSite = .e,
        translation: TagTranslation? = nil
    ) {
        let grouped = Self.groupNamespacedTags(namespacedTags)
        let webURL: String?
        if info.gid > 0, !info.token.isEmpty, info.token != "local" {
            webURL = EhURL.galleryDetail(site, gid: info.gid, token: info.token)
        } else {
            webURL = nil
        }
        let translated = Self.translateTags(grouped, translation: translation)
        self.init(
            gid: info.gid,
            token: info.token,
            title: info.title,
            titleJpn: info.titleJpn,
            category: info.category.rawValue,
            categoryName: Self.englishCategoryName(info.category),
            posted: info.posted,
            uploader: info.uploader,
            rating: info.rating,
            pages: max(pages, info.pages),
            simpleLanguage: info.simpleLanguage,
            downloadLabel: downloadLabel,
            downloadTime: downloadTime,
            site: webURL == nil ? nil : site.domain,
            web: webURL,
            tags: grouped,
            tagsZh: translated.grouped.isEmpty ? nil : translated.grouped,
            tagsZhList: translated.flat.isEmpty ? nil : translated.flat
        )
    }

    /// 展开为有序的原始英文带命名空间标签（如 `female:big breasts`）
    public var namespacedTags: [String] {
        var result: [String] = []
        for ns in Self.sortedNamespaces(Array(tags.keys)) {
            guard let list = tags[ns] else { continue }
            for tag in list where !tag.isEmpty {
                result.append("\(ns):\(tag)")
            }
        }
        return result
    }

    /// 主作者（优先 `artist` 首项，其次 `group` 首项）
    public var primaryArtistOrGroup: String? {
        if let artist = tags["artist"]?.first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            return artist.trimmingCharacters(in: .whitespaces)
        }
        if let group = tags["group"]?.first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            return group.trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    /// 是否带有有效的 E-Hentai 画廊身份（非本地相册/普通归档）
    public var hasValidEhIdentity: Bool {
        gid > 0 && !token.isEmpty && token != "local"
    }

    /// 还原为 `GalleryInfo`
    public func toGalleryInfo() -> GalleryInfo {
        var gi = GalleryInfo(
            gid: gid,
            token: token,
            title: title,
            titleJpn: titleJpn,
            thumb: nil,
            category: EhCategory(rawValue: category),
            posted: posted,
            uploader: uploader,
            rating: rating,
            simpleTags: namespacedTags.isEmpty ? nil : namespacedTags,
            pages: pages,
            simpleLanguage: simpleLanguage
        )
        if gi.simpleLanguage == nil {
            gi.generateSimpleLanguage()
        }
        return gi
    }

    // MARK: - JSON 编解码

    public func encodeJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    public static func decodeJSON(_ data: Data) throws -> GallerySidecarMetadata {
        try JSONDecoder().decode(GallerySidecarMetadata.self, from: data)
    }

    // MARK: - 标签分组与翻译

    /// 将 `["female:a", "artist:b"]` 按命名空间分组去重（保持原序）
    public static func groupNamespacedTags(_ list: [String]) -> [String: [String]] {
        var result: [String: [String]] = [:]
        var seen: [String: Set<String>] = [:]
        for raw in list {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let ns: String
            let name: String
            if let colon = trimmed.firstIndex(of: ":") {
                let rawNs = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
                ns = TagTranslation.prefixToNamespace(rawNs + ":") ?? (rawNs.isEmpty ? "misc" : rawNs)
                name = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            } else {
                ns = "misc"
                name = trimmed
            }
            guard !name.isEmpty else { continue }
            if seen[ns, default: []].insert(name).inserted {
                result[ns, default: []].append(name)
            }
        }
        return result
    }

    public static func sortedNamespaces(_ keys: [String]) -> [String] {
        let rank = Dictionary(uniqueKeysWithValues: orderedNamespaces.enumerated().map { ($1, $0) })
        return keys.sorted { a, b in
            let ra = rank[a] ?? Int.max
            let rb = rank[b] ?? Int.max
            return ra != rb ? ra < rb : a < b
        }
    }

    /// 依据翻译库生成中文分组标签与扁平中文标签；未加载翻译库时返回空结果
    public static func translateTags(
        _ grouped: [String: [String]],
        translation: TagTranslation?
    ) -> (grouped: [String: [String]], flat: [String]) {
        guard let translation, !grouped.isEmpty else { return ([:], []) }
        var zhGrouped: [String: [String]] = [:]
        var zhFlat: [String] = []
        for ns in sortedNamespaces(Array(grouped.keys)) {
            guard let items = grouped[ns], !items.isEmpty else { continue }
            let nsZh = translation.getTranslation("n:" + ns) ?? defaultChineseNamespace(ns)
            var prefix = TagTranslation.namespaceToPrefix(ns) ?? ""
            if !prefix.isEmpty, !prefix.hasSuffix(":") { prefix += ":" }
            var translatedValues: [String] = []
            for item in items {
                let valueZh = translation.getTranslation(prefix + item) ?? translation.getTranslation(item) ?? item
                translatedValues.append(valueZh)
                zhFlat.append("\(nsZh):\(valueZh)")
            }
            zhGrouped[nsZh, default: []].append(contentsOf: translatedValues)
        }
        return (zhGrouped, zhFlat)
    }

    public static func defaultChineseNamespace(_ namespace: String) -> String {
        switch namespace {
        case "language": return "语言"
        case "parody": return "原作"
        case "character": return "角色"
        case "group": return "团队"
        case "artist": return "艺术家"
        case "cosplayer": return "Coser"
        case "female": return "女性"
        case "male": return "男性"
        case "mixed": return "混合"
        case "other": return "其他"
        case "location": return "地点"
        case "reclass": return "重新分类"
        case "misc": return "杂项"
        default: return namespace
        }
    }

    /// 面向外部标准（ComicInfo.xml / JSON）的标准英文分类名
    public static func englishCategoryName(_ category: EhCategory) -> String {
        switch category {
        case .doujinshi: return "Doujinshi"
        case .manga: return "Manga"
        case .artistCG: return "Artist CG"
        case .gameCG: return "Game CG"
        case .western: return "Western"
        case .nonH: return "Non-H"
        case .imageSet: return "Image Set"
        case .cosplay: return "Cosplay"
        case .asianPorn: return "Asian Porn"
        case .misc: return "Misc"
        default: return "Unknown"
        }
    }

    /// 中文分类名（用于中文摘要）
    public static func chineseCategoryName(_ category: EhCategory) -> String {
        switch category {
        case .doujinshi: return "同人志"
        case .manga: return "漫画"
        case .artistCG: return "画师 CG"
        case .gameCG: return "游戏 CG"
        case .western: return "西方"
        case .nonH: return "非 H"
        case .imageSet: return "图集"
        case .cosplay: return "Cosplay"
        case .asianPorn: return "亚洲"
        case .misc: return "杂项"
        default: return "未知"
        }
    }
}

/// 导出 `.cbz` 的文件命名方案
public enum CBZExportNaming: String, CaseIterable, Codable, Sendable, Hashable {
    /// `[作者] 标题.cbz`（默认；无作者或标题已含该作者前缀时退化为 `标题.cbz`）
    case artistTitle = "artist_title"
    /// `标题.cbz`
    case titleOnly = "title_only"
    /// `gid-标题.cbz`
    case gidTitle = "gid_title"

    /// 预留 `.cbz` 与去重后缀 `(12345678)` 后的基名 UTF-8 上限
    private static let maxBasenameUTF8Bytes = 255 - ".cbz".utf8.count - 16

    /// 生成合法的 `.cbz` 文件名（不含目录）
    public static func filename(
        naming: CBZExportNaming,
        gid: Int64,
        title: String?,
        titleJpn: String?,
        preferJapanese: Bool,
        artistOrGroup: String?
    ) -> String {
        let chosenTitle: String
        if preferJapanese {
            chosenTitle = (titleJpn?.isEmpty == false ? titleJpn : title) ?? ""
        } else {
            chosenTitle = (title?.isEmpty == false ? title : titleJpn) ?? ""
        }
        let cleanTitle = chosenTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackTitle = cleanTitle.isEmpty ? "gallery-\(gid)" : cleanTitle

        let rawStem: String
        switch naming {
        case .artistTitle:
            if let artist = artistOrGroup?.trimmingCharacters(in: .whitespacesAndNewlines),
               !artist.isEmpty,
               !titleAlreadyStartsWithArtist(fallbackTitle, artist: artist) {
                rawStem = "[\(artist)] \(fallbackTitle)"
            } else {
                rawStem = fallbackTitle
            }
        case .titleOnly:
            rawStem = fallbackTitle
        case .gidTitle:
            rawStem = "\(gid)-\(fallbackTitle)"
        }

        var stem = SpiderNaming.sanitizeFilename(rawStem)
        stem = truncateUTF8(stem, maxBytes: maxBasenameUTF8Bytes)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while stem.hasPrefix(".") { stem.removeFirst() }
        if stem.isEmpty { stem = "gallery-\(gid)" }
        return stem + ".cbz"
    }

    /// 若文件名已存在，依次尝试 `基名 (gid).cbz`、`基名 (gid-2).cbz` …
    public static func deduplicatedFilename(
        baseFilename: String,
        gid: Int64,
        exists: (String) -> Bool
    ) -> String {
        if !exists(baseFilename) { return baseFilename }
        let ext = ".cbz"
        let stem = baseFilename.lowercased().hasSuffix(ext)
            ? String(baseFilename.dropLast(ext.count))
            : baseFilename
        let withGid = "\(stem) (\(gid))\(ext)"
        if !exists(withGid) { return withGid }
        var n = 2
        while true {
            let candidate = "\(stem) (\(gid)-\(n))\(ext)"
            if !exists(candidate) { return candidate }
            n += 1
        }
    }

    /// 检查标题开头的括号/方括号区块（如 `(C99) [Circle (Artist)]` 或 `[Artist]`）是否已包含该作者名
    static func titleAlreadyStartsWithArtist(_ title: String, artist: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !artist.isEmpty else { return false }
        var idx = trimmed.startIndex
        var headerParts: [String] = []
        while idx < trimmed.endIndex {
            while idx < trimmed.endIndex, trimmed[idx].isWhitespace {
                idx = trimmed.index(after: idx)
            }
            guard idx < trimmed.endIndex else { break }
            let open = trimmed[idx]
            let close: Character
            if open == "[" { close = "]" }
            else if open == "(" { close = ")" }
            else if open == "（" { close = "）" }
            else if open == "【" { close = "】" }
            else { break }

            var depth = 0
            let start = idx
            var end: String.Index?
            var cursor = idx
            while cursor < trimmed.endIndex {
                let ch = trimmed[cursor]
                if ch == open { depth += 1 }
                else if ch == close {
                    depth -= 1
                    if depth == 0 {
                        end = trimmed.index(after: cursor)
                        break
                    }
                }
                cursor = trimmed.index(after: cursor)
            }
            guard let blockEnd = end else { break }
            headerParts.append(String(trimmed[start..<blockEnd]))
            idx = blockEnd
        }
        guard !headerParts.isEmpty else { return false }
        let normalizedHeader = normalizeForMatch(headerParts.joined(separator: " "))
        let normalizedArtist = normalizeForMatch(artist)
        guard !normalizedArtist.isEmpty else { return false }
        return normalizedHeader.contains(normalizedArtist)
    }

    private static func normalizeForMatch(_ s: String) -> String {
        s.lowercased()
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func truncateUTF8(_ s: String, maxBytes: Int) -> String {
        guard !s.isEmpty, maxBytes > 0 else { return s }
        var count = 0
        var out = String.UnicodeScalarView()
        for scalar in s.unicodeScalars {
            let n = scalar.utf8.count
            if count + n > maxBytes { break }
            count += n
            out.append(scalar)
        }
        return String(out)
    }
}
