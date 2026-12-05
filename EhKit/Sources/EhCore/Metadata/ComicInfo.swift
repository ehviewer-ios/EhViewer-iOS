import Foundation

/// 标准 `ComicInfo.xml`（ComicInfo v2.0 / Anansi Project 规范）读写模型。
///
/// 兼容 Komga / Kavita / LANraragi / Panels / Chunky / YACReader / Calibre 等外部漫画库与阅读器：
/// - `<Tags>` 保持原始英文带命名空间（如 `female:big breasts, artist:xxx`）；
/// - `<Summary>` 另存一份中文标签汇总，方便在第三方阅读器中直接展示与中文检索；
/// - `<Web>` 写入画廊地址，与现有 `ComicInfoParser` 100% 兼容。
public struct ComicInfo: Sendable, Hashable {
    public static let filename = ComicInfoParser.filename

    public var title: String?
    public var series: String?
    public var localizedSeries: String?
    public var summary: String?
    public var notes: String?
    public var year: Int?
    public var month: Int?
    public var day: Int?
    public var writer: String?
    public var penciller: String?
    public var publisher: String?
    public var genre: String?
    public var tags: [String]
    public var web: String?
    public var pageCount: Int?
    public var languageISO: String?
    public var manga: String?
    public var characters: String?
    public var ageRating: String?
    public var communityRating: Float?

    public init(
        title: String? = nil,
        series: String? = nil,
        localizedSeries: String? = nil,
        summary: String? = nil,
        notes: String? = nil,
        year: Int? = nil,
        month: Int? = nil,
        day: Int? = nil,
        writer: String? = nil,
        penciller: String? = nil,
        publisher: String? = nil,
        genre: String? = nil,
        tags: [String] = [],
        web: String? = nil,
        pageCount: Int? = nil,
        languageISO: String? = nil,
        manga: String? = nil,
        characters: String? = nil,
        ageRating: String? = nil,
        communityRating: Float? = nil
    ) {
        self.title = title
        self.series = series
        self.localizedSeries = localizedSeries
        self.summary = summary
        self.notes = notes
        self.year = year
        self.month = month
        self.day = day
        self.writer = writer
        self.penciller = penciller
        self.publisher = publisher
        self.genre = genre
        self.tags = tags
        self.web = web
        self.pageCount = pageCount
        self.languageISO = languageISO
        self.manga = manga
        self.characters = characters
        self.ageRating = ageRating
        self.communityRating = communityRating
    }

    /// 由 `GallerySidecarMetadata` 构造标准 `ComicInfo`
    public init(from meta: GallerySidecarMetadata, preferJapanese: Bool = false) {
        let primaryTitle: String?
        let secondaryTitle: String?
        if preferJapanese {
            primaryTitle = (meta.titleJpn?.isEmpty == false) ? meta.titleJpn : meta.title
            secondaryTitle = (meta.title?.isEmpty == false && meta.title != primaryTitle) ? meta.title : nil
        } else {
            primaryTitle = (meta.title?.isEmpty == false) ? meta.title : meta.titleJpn
            secondaryTitle = (meta.titleJpn?.isEmpty == false && meta.titleJpn != primaryTitle) ? meta.titleJpn : nil
        }

        let artists = meta.tags["artist"] ?? []
        let groups = meta.tags["group"] ?? []
        let parodies = (meta.tags["parody"] ?? []).filter { $0.lowercased() != "original" }
        let chars = (meta.tags["character"] ?? []) + (meta.tags["cosplayer"] ?? [])
        let cat = EhCategory(rawValue: meta.category)

        var genres: [String] = []
        if cat != .unknown { genres.append(meta.categoryName) }
        if let label = meta.downloadLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
           !label.isEmpty,
           !genres.contains(where: { $0.caseInsensitiveCompare(label) == .orderedSame }) {
            genres.append(label)
        }

        let date = Self.parsePostedDate(meta.posted)
        let langISO = Self.resolveLanguageISO(languageTags: meta.tags["language"] ?? [],
                                              simpleLanguage: meta.simpleLanguage)

        // 中文摘要：分类 / 下载分组 / 中文标签
        var summaryLines: [String] = []
        if cat != .unknown {
            summaryLines.append("分类：\(GallerySidecarMetadata.chineseCategoryName(cat))")
        }
        if let label = meta.downloadLabel, !label.isEmpty {
            summaryLines.append("分组：\(label)")
        }
        if let zhGrouped = meta.tagsZh, !zhGrouped.isEmpty {
            // 按规范中文命名空间顺序输出
            let orderedZhNs = GallerySidecarMetadata.orderedNamespaces.map {
                GallerySidecarMetadata.defaultChineseNamespace($0)
            }
            var emitted = Set<String>()
            for ns in orderedZhNs {
                if let vals = zhGrouped[ns], !vals.isEmpty {
                    summaryLines.append("\(ns)：\(vals.joined(separator: "、"))")
                    emitted.insert(ns)
                }
            }
            for ns in zhGrouped.keys.sorted() where !emitted.contains(ns) {
                if let vals = zhGrouped[ns], !vals.isEmpty {
                    summaryLines.append("\(ns)：\(vals.joined(separator: "、"))")
                }
            }
        }

        // Notes：来源与补充信息
        var noteParts: [String] = []
        if meta.hasValidEhIdentity {
            noteParts.append("GID: \(meta.gid)")
        }
        if let uploader = meta.uploader, !uploader.isEmpty {
            noteParts.append("Uploader: \(uploader)")
        }
        if let posted = meta.posted, !posted.isEmpty {
            noteParts.append("Posted: \(posted)")
        }
        if let label = meta.downloadLabel, !label.isEmpty {
            noteParts.append("Label: \(label)")
        }
        if let titleJpn = meta.titleJpn, !titleJpn.isEmpty, titleJpn != primaryTitle {
            noteParts.append("Japanese Title: \(titleJpn)")
        }

        let ageRating: String?
        switch cat {
        case .nonH: ageRating = "Everyone"
        case .unknown: ageRating = nil
        default: ageRating = "Adults Only 18+"
        }

        let mangaFlag: String? = (cat == .western) ? "No" : "YesAndRightToLeft"

        self.init(
            title: primaryTitle,
            series: parodies.isEmpty ? nil : parodies.joined(separator: ", "),
            localizedSeries: secondaryTitle,
            summary: summaryLines.isEmpty ? nil : summaryLines.joined(separator: "\n"),
            notes: noteParts.isEmpty ? nil : noteParts.joined(separator: "\n"),
            year: date?.year,
            month: date?.month,
            day: date?.day,
            writer: artists.isEmpty ? nil : artists.joined(separator: ", "),
            penciller: artists.isEmpty ? nil : artists.joined(separator: ", "),
            publisher: groups.isEmpty ? nil : groups.joined(separator: ", "),
            genre: genres.isEmpty ? nil : genres.joined(separator: ", "),
            tags: meta.namespacedTags,
            web: meta.web,
            pageCount: meta.pages > 0 ? meta.pages : nil,
            languageISO: langISO,
            manga: mangaFlag,
            characters: chars.isEmpty ? nil : chars.joined(separator: ", "),
            ageRating: ageRating,
            communityRating: meta.rating > 0 ? meta.rating : nil
        )
    }

    // MARK: - XML 序列化

    public func toXML() -> String {
        var lines: [String] = [
            "<?xml version=\"1.0\" encoding=\"utf-8\"?>",
            "<ComicInfo xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\" xmlns:xsd=\"http://www.w3.org/2001/XMLSchema\">",
        ]
        func append(_ tag: String, _ value: String?) {
            guard let value, !value.isEmpty else { return }
            lines.append("  <\(tag)>\(Self.escapeXML(value))</\(tag)>")
        }
        append("Title", title)
        append("Series", series)
        append("LocalizedSeries", localizedSeries)
        append("Summary", summary)
        append("Notes", notes)
        if let year { append("Year", String(year)) }
        if let month { append("Month", String(month)) }
        if let day { append("Day", String(day)) }
        append("Writer", writer)
        append("Penciller", penciller)
        append("Publisher", publisher)
        append("Genre", genre)
        if !tags.isEmpty {
            append("Tags", tags.joined(separator: ", "))
        }
        append("Web", web)
        if let pageCount, pageCount > 0 { append("PageCount", String(pageCount)) }
        append("LanguageISO", languageISO)
        append("Manga", manga)
        append("Characters", characters)
        append("AgeRating", ageRating)
        if let communityRating, communityRating > 0 {
            let clamped = min(max(communityRating, 0), 5)
            append("CommunityRating", String(format: "%.2f", clamped))
        }
        lines.append("</ComicInfo>")
        return lines.joined(separator: "\n") + "\n"
    }

    public func toXMLData() -> Data {
        Data(toXML().utf8)
    }

    // MARK: - XML 解析（纯 Foundation，Linux / iOS 行为完全一致）

    private static let maxXMLBytes = 512 * 1024

    public static func parse(data: Data?) -> ComicInfo? {
        guard let data, !data.isEmpty, data.count <= maxXMLBytes else { return nil }
        return parse(xml: String(decoding: data, as: UTF8.self))
    }

    public static func parse(xml: String?) -> ComicInfo? {
        guard let xml, !xml.isEmpty, xml.range(of: "<ComicInfo", options: .caseInsensitive) != nil else {
            return nil
        }
        func element(_ name: String) -> String? {
            let pattern = "<\(name)(?:\\s[^>]*)?>([\\s\\S]*?)</\(name)>"
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let match = re.firstMatch(in: xml, range: NSRange(xml.startIndex..., in: xml)),
                  let range = Range(match.range(at: 1), in: xml) else {
                return nil
            }
            let raw = String(xml[range])
            let decoded = unescapeXML(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            return decoded.isEmpty ? nil : decoded
        }

        let tagsRaw = element("Tags") ?? ""
        let parsedTags = tagsRaw
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let info = ComicInfo(
            title: element("Title"),
            series: element("Series"),
            localizedSeries: element("LocalizedSeries"),
            summary: element("Summary"),
            notes: element("Notes"),
            year: element("Year").flatMap(Int.init),
            month: element("Month").flatMap(Int.init),
            day: element("Day").flatMap(Int.init),
            writer: element("Writer"),
            penciller: element("Penciller"),
            publisher: element("Publisher"),
            genre: element("Genre"),
            tags: parsedTags,
            web: element("Web"),
            pageCount: element("PageCount").flatMap(Int.init),
            languageISO: element("LanguageISO"),
            manga: element("Manga"),
            characters: element("Characters"),
            ageRating: element("AgeRating"),
            communityRating: element("CommunityRating").flatMap(Float.init)
        )
        return info
    }

    // MARK: - 反向提取用于导入

    /// 从 `<Web>` 解析 E-Hentai 的 gid/token
    public var ehIdentity: GalleryDetailUrlParser.Result? {
        guard let web, !web.isEmpty else { return nil }
        return GalleryDetailUrlParser.parse(web, strict: true)
    }

    /// 结合 `<Tags>`、`<Writer>`、`<Publisher>`、`<Series>`、`<Characters>`、`<LanguageISO>` 汇总带命名空间标签
    public func extractNamespacedTags() -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        func add(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let normalized: String
            if let colon = trimmed.firstIndex(of: ":") {
                let nsRaw = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
                let ns = TagTranslation.prefixToNamespace(nsRaw + ":") ?? (nsRaw.isEmpty ? "misc" : nsRaw)
                let body = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                guard !body.isEmpty else { return }
                normalized = "\(ns):\(body)"
            } else {
                normalized = "misc:\(trimmed)"
            }
            if seen.insert(normalized.lowercased()).inserted {
                result.append(normalized)
            }
        }
        func addCommaSeparated(_ raw: String?, namespace: String) {
            guard let raw else { return }
            for part in raw.split(separator: ",") {
                let item = part.trimmingCharacters(in: .whitespacesAndNewlines)
                if !item.isEmpty { add("\(namespace):\(item)") }
            }
        }

        for t in tags { add(t) }
        addCommaSeparated(writer ?? penciller, namespace: "artist")
        addCommaSeparated(publisher, namespace: "group")
        addCommaSeparated(characters, namespace: "character")
        addCommaSeparated(series, namespace: "parody")
        if let langISO = languageISO, let tagLang = Self.isoToLanguageTag(langISO) {
            add("language:\(tagLang)")
        }
        return result
    }

    /// 从 `<Genre>` 推断画廊分类
    public var inferredCategory: EhCategory {
        guard let genre else { return .unknown }
        for part in genre.split(separator: ",") {
            let cat = EhCategory.from(string: part.trimmingCharacters(in: .whitespacesAndNewlines))
            if cat != .unknown { return cat }
        }
        return .unknown
    }

    /// 格式化日期 `YYYY-MM-DD`
    public var formattedDate: String? {
        guard let year else { return nil }
        if let month, let day {
            return String(format: "%04d-%02d-%02d", year, month, day)
        }
        if let month {
            return String(format: "%04d-%02d", year, month)
        }
        return String(format: "%04d", year)
    }

    // MARK: - 工具

    private static let languageTagToISO: [String: String] = [
        "chinese": "zh",
        "japanese": "ja",
        "english": "en",
        "korean": "ko",
        "spanish": "es",
        "russian": "ru",
        "french": "fr",
        "portuguese": "pt",
        "thai": "th",
        "german": "de",
        "italian": "it",
        "vietnamese": "vi",
        "polish": "pl",
        "hungarian": "hu",
        "dutch": "nl",
    ]

    private static let simpleLanguageToISO: [String: String] = [
        "ZH": "zh", "JA": "ja", "EN": "en", "KO": "ko", "ES": "es", "RU": "ru",
        "FR": "fr", "PT": "pt", "TH": "th", "DE": "de", "IT": "it", "VI": "vi",
        "PL": "pl", "HU": "hu", "NL": "nl",
    ]

    static func resolveLanguageISO(languageTags: [String], simpleLanguage: String?) -> String? {
        for raw in languageTags {
            let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let iso = languageTagToISO[key] { return iso }
        }
        if let simple = simpleLanguage?.uppercased(), let iso = simpleLanguageToISO[simple] {
            return iso
        }
        return nil
    }

    static func isoToLanguageTag(_ iso: String) -> String? {
        let lower = iso.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = lower.split(separator: "-").first.map(String.init) ?? lower
        return languageTagToISO.first(where: { $0.value == base })?.key
    }

    static func parsePostedDate(_ posted: String?) -> (year: Int, month: Int, day: Int)? {
        guard let posted else { return nil }
        let pattern = #"(\d{4})-(\d{1,2})-(\d{1,2})"#
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: posted, range: NSRange(posted.startIndex..., in: posted)),
              let yr = Range(m.range(at: 1), in: posted),
              let mr = Range(m.range(at: 2), in: posted),
              let dr = Range(m.range(at: 3), in: posted),
              let y = Int(posted[yr]), let mo = Int(posted[mr]), let d = Int(posted[dr]),
              (1...12).contains(mo), (1...31).contains(d) else {
            return nil
        }
        return (y, mo, d)
    }

    static func escapeXML(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for scalar in s.unicodeScalars {
            let v = scalar.value
            // 剔除 XML 1.0 非法控制字符
            if v < 0x20 && v != 0x09 && v != 0x0A && v != 0x0D { continue }
            switch scalar {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&apos;"
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    static func unescapeXML(_ s: String) -> String {
        var text = s
        // 支持 CDATA
        if text.hasPrefix("<![CDATA["), text.hasSuffix("]]>") {
            text = String(text.dropFirst(9).dropLast(3))
            return text
        }
        guard text.contains("&") else { return text }
        var out = ""
        out.reserveCapacity(text.count)
        var i = text.startIndex
        while i < text.endIndex {
            if text[i] == "&", let semi = text[i...].firstIndex(of: ";") {
                let entity = String(text[text.index(after: i)..<semi])
                if let decoded = decodeEntity(entity) {
                    out.append(decoded)
                    i = text.index(after: semi)
                    continue
                }
            }
            out.append(text[i])
            i = text.index(after: i)
        }
        return out
    }

    private static func decodeEntity(_ entity: String) -> String? {
        switch entity {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        default:
            if entity.hasPrefix("#x") || entity.hasPrefix("#X"),
               let code = UInt32(entity.dropFirst(2), radix: 16),
               let scalar = Unicode.Scalar(code) {
                return String(scalar)
            }
            if entity.hasPrefix("#"),
               let code = UInt32(entity.dropFirst(1), radix: 10),
               let scalar = Unicode.Scalar(code) {
                return String(scalar)
            }
            return nil
        }
    }
}
