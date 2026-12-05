import Foundation
import Testing
@testable import EhCore

@Suite struct GalleryMetadataTests {
    /// 构造小型测试翻译库（严格按 key 字节序升序排列）
    private func makeTranslation() throws -> TagTranslation {
        let pairs: [(String, String)] = [
            ("a:sample artist", "示例画师"),
            ("f:big breasts", "巨乳"),
            ("f:solo female", "单女主"),
            ("l:chinese", "中文"),
            ("l:translated", "翻译"),
            ("n:artist", "艺术家"),
            ("n:female", "女性"),
            ("n:language", "语言"),
            ("n:parody", "原作"),
            ("p:original", "原创"),
        ].sorted { $0.0 < $1.0 }
        let body = pairs.map { k, v in
            "\(k)\r\(Data(v.utf8).base64EncodedString())\n"
        }.joined()
        let bodyData = Data(body.utf8)
        let len = UInt32(bodyData.count).bigEndian
        var raw = withUnsafeBytes(of: len) { Data($0) }
        raw.append(bodyData)
        return try TagTranslation(name: "test", data: raw)
    }

    @Test func sidecarMetadataRoundTripWithChineseTags() throws {
        let translation = try makeTranslation()
        let gi = GalleryInfo(
            gid: 1_234_567,
            token: "abcdef1234",
            title: "[Circle] Sample & <Title>",
            titleJpn: "[サークル] サンプルタイトル",
            category: .doujinshi,
            posted: "2026-05-18 14:30",
            uploader: "test_user",
            rating: 4.5,
            pages: 32
        )
        let tags = [
            "female:big breasts",
            "female:solo female",
            "artist:sample artist",
            "language:chinese",
            "language:translated",
            "parody:original",
            "group:test circle",
        ]
        let meta = GallerySidecarMetadata(
            info: gi,
            pages: 32,
            downloadLabel: "精选",
            downloadTime: 1_700_000_000_000,
            namespacedTags: tags,
            site: .ex,
            translation: translation
        )

        #expect(meta.schemaVersion == 1)
        #expect(meta.categoryName == "Doujinshi")
        #expect(meta.primaryArtistOrGroup == "sample artist")
        #expect(meta.web == "https://exhentai.org/g/1234567/abcdef1234/")
        #expect(meta.tags["female"] == ["big breasts", "solo female"])
        #expect(meta.tagsZh?["女性"] == ["巨乳", "单女主"])
        #expect(meta.tagsZh?["语言"] == ["中文", "翻译"])
        #expect(meta.tagsZhList?.contains("女性:巨乳") == true)
        #expect(meta.tagsZhList?.contains("艺术家:示例画师") == true)

        let data = try meta.encodeJSON()
        let decoded = try GallerySidecarMetadata.decodeJSON(data)
        #expect(decoded == meta)
        #expect(decoded.toGalleryInfo().titleJpn == "[サークル] サンプルタイトル")
        #expect(decoded.toGalleryInfo().simpleLanguage == "ZH")
    }

    @Test func comicInfoSerializesAndParsesAllFields() throws {
        let translation = try makeTranslation()
        let gi = GalleryInfo(
            gid: 900_000_002,
            token: "0123456789",
            title: "Sample & <Gallery> \"Quoted\"",
            titleJpn: "サンプル＆ギャラリー",
            category: .doujinshi,
            posted: "2025-11-03 09:15",
            uploader: "alice",
            rating: 4.75,
            pages: 48
        )
        let meta = GallerySidecarMetadata(
            info: gi,
            pages: 48,
            downloadLabel: "收藏",
            downloadTime: 1_700_000_000_000,
            namespacedTags: [
                "language:chinese",
                "language:translated",
                "parody:original",
                "parody:touhou project",
                "artist:sample artist",
                "group:moon circle",
                "character:reimu hakurei",
                "female:big breasts",
            ],
            site: .e,
            translation: translation
        )

        let comic = ComicInfo(from: meta, preferJapanese: false)
        // <Tags> 保持原始英文带命名空间
        #expect(comic.tags.contains("female:big breasts"))
        #expect(comic.tags.contains("language:chinese"))
        #expect(comic.tags.contains("parody:original"))
        // <Series> 过滤掉 original，保留真实原作
        #expect(comic.series == "touhou project")
        #expect(comic.writer == "sample artist")
        #expect(comic.publisher == "moon circle")
        #expect(comic.characters == "reimu hakurei")
        #expect(comic.languageISO == "zh")
        #expect(comic.year == 2025)
        #expect(comic.month == 11)
        #expect(comic.day == 3)
        #expect(comic.ageRating == "Adults Only 18+")
        #expect(comic.manga == "YesAndRightToLeft")
        // <Summary> 另存中文标签汇总
        #expect(comic.summary?.contains("分类：同人志") == true)
        #expect(comic.summary?.contains("分组：收藏") == true)
        #expect(comic.summary?.contains("女性：巨乳") == true)

        let xml = comic.toXML()
        // 与旧 ComicInfoParser 100% 兼容
        let legacy = try #require(ComicInfoParser.parse(xml))
        #expect(legacy.gid == 900_000_002)
        #expect(legacy.token == "0123456789")

        // 完整解析往返
        let parsed = try #require(ComicInfo.parse(xml: xml))
        #expect(parsed.title == "Sample & <Gallery> \"Quoted\"")
        #expect(parsed.localizedSeries == "サンプル＆ギャラリー")
        #expect(parsed.series == "touhou project")
        #expect(parsed.writer == "sample artist")
        #expect(parsed.publisher == "moon circle")
        #expect(parsed.characters == "reimu hakurei")
        #expect(parsed.languageISO == "zh")
        #expect(parsed.year == 2025)
        #expect(parsed.month == 11)
        #expect(parsed.day == 3)
        #expect(parsed.pageCount == 48)
        #expect(parsed.inferredCategory == .doujinshi)
        #expect(parsed.ehIdentity?.gid == 900_000_002)
        #expect(parsed.tags.contains("female:big breasts"))
        #expect(parsed.summary?.contains("女性：巨乳") == true)
    }

    @Test func comicInfoNonHAndWesternMapping() {
        let nonH = GallerySidecarMetadata(
            info: GalleryInfo(gid: 1, token: "abc1234567", title: "Landscape", category: .nonH),
            pages: 10, downloadLabel: nil, downloadTime: 0, namespacedTags: ["language:english"]
        )
        let comicNonH = ComicInfo(from: nonH)
        #expect(comicNonH.ageRating == "Everyone")
        #expect(comicNonH.languageISO == "en")

        let western = GallerySidecarMetadata(
            info: GalleryInfo(gid: 2, token: "abc1234567", title: "Comic", category: .western),
            pages: 10, downloadLabel: nil, downloadTime: 0, namespacedTags: []
        )
        #expect(ComicInfo(from: western).manga == "No")
    }

    @Test func comicInfoExtractsTagsFromExternalReaderXML() throws {
        let external = """
        <?xml version="1.0" encoding="utf-8"?>
        <ComicInfo>
          <Title>External Book</Title>
          <Writer>Artist One, Artist Two</Writer>
          <Publisher>Some Circle</Publisher>
          <Series>Some Series</Series>
          <Characters>Hero</Characters>
          <LanguageISO>ja</LanguageISO>
          <Genre>Manga</Genre>
          <Tags>female:glasses, pure tag</Tags>
        </ComicInfo>
        """
        let parsed = try #require(ComicInfo.parse(xml: external))
        let tags = parsed.extractNamespacedTags()
        #expect(tags.contains("female:glasses"))
        #expect(tags.contains("misc:pure tag"))
        #expect(tags.contains("artist:Artist One"))
        #expect(tags.contains("artist:Artist Two"))
        #expect(tags.contains("group:Some Circle"))
        #expect(tags.contains("parody:Some Series"))
        #expect(tags.contains("character:Hero"))
        #expect(tags.contains("language:japanese"))
        #expect(parsed.inferredCategory == .manga)
    }

    @Test func cbzExportNamingRules() {
        // 默认：[作者] 标题.cbz
        #expect(
            CBZExportNaming.filename(
                naming: .artistTitle, gid: 42, title: "Summer Days", titleJpn: nil,
                preferJapanese: false, artistOrGroup: "alice"
            ) == "[alice] Summer Days.cbz"
        )
        // 标题开头已含该作者时不重复拼接
        #expect(
            CBZExportNaming.filename(
                naming: .artistTitle, gid: 42, title: "(C105) [Moon (alice)] Summer Days", titleJpn: nil,
                preferJapanese: false, artistOrGroup: "alice"
            ) == "(C105) [Moon (alice)] Summer Days.cbz"
        )
        #expect(
            CBZExportNaming.filename(
                naming: .artistTitle, gid: 42, title: "[alice] Summer Days", titleJpn: nil,
                preferJapanese: false, artistOrGroup: "alice"
            ) == "[alice] Summer Days.cbz"
        )
        // 无作者退化为标题
        #expect(
            CBZExportNaming.filename(
                naming: .artistTitle, gid: 42, title: "No Artist: A/B", titleJpn: nil,
                preferJapanese: false, artistOrGroup: nil
            ) == "No Artist AB.cbz"
        )
        // 标题模式 & gid-标题模式
        #expect(
            CBZExportNaming.filename(
                naming: .titleOnly, gid: 42, title: "EN", titleJpn: "日本語",
                preferJapanese: true, artistOrGroup: "alice"
            ) == "日本語.cbz"
        )
        #expect(
            CBZExportNaming.filename(
                naming: .gidTitle, gid: 42, title: "Book", titleJpn: nil,
                preferJapanese: false, artistOrGroup: "alice"
            ) == "42-Book.cbz"
        )
        // 重名去重
        var used: Set<String> = ["[alice] Book.cbz", "[alice] Book (42).cbz"]
        let dedup = CBZExportNaming.deduplicatedFilename(baseFilename: "[alice] Book.cbz", gid: 42) {
            used.contains($0)
        }
        #expect(dedup == "[alice] Book (42-2).cbz")
        used.insert(dedup)
    }
}
