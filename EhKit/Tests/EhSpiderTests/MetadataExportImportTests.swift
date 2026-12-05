import EhCore
import EhStorage
import Foundation
import Testing
import ZIPFoundation
@testable import EhSpider

@MainActor
@Suite struct MetadataExportImportTests {
    private func makeTranslation() throws -> TagTranslation {
        let pairs: [(String, String)] = [
            ("a:test artist", "测试画师"),
            ("f:glasses", "眼镜"),
            ("l:chinese", "中文"),
            ("n:artist", "艺术家"),
            ("n:female", "女性"),
            ("n:language", "语言"),
        ].sorted { $0.0 < $1.0 }
        let body = pairs.map { "\($0.0)\r\(Data($0.1.utf8).base64EncodedString())\n" }.joined()
        let bodyData = Data(body.utf8)
        let len = UInt32(bodyData.count).bigEndian
        var raw = withUnsafeBytes(of: len) { Data($0) }
        raw.append(bodyData)
        return try TagTranslation(name: "zh", data: raw)
    }

    private func makeManager(dirs: TestDirs) throws -> (EhDatabase, DownloadManager) {
        let clock = TestClock()
        let db = try EhDatabase.inMemory(now: clock.now)
        let registry = GalleryLoaderRegistry(environment: dirs.environment(FakeProvider(), database: db))
        let manager = DownloadManager(
            database: db,
            registry: registry,
            location: DownloadLocation(root: dirs.download, database: db),
            spiderInfoCache: SpiderInfoCache(directory: dirs.spiderInfo),
            now: clock.now
        )
        return (db, manager)
    }

    private func seedDownloadedGallery(
        manager: DownloadManager,
        db: EhDatabase,
        dirs: TestDirs,
        gid: Int64,
        title: String,
        titleJpn: String? = nil,
        label: String? = nil,
        tags: [String] = []
    ) throws -> (DownloadInfo, URL, GalleryTags?) {
        let gi = GalleryInfo(
            gid: gid,
            token: "tok\(gid)0000",
            title: title,
            titleJpn: titleJpn,
            category: .doujinshi,
            posted: "2026-04-01 10:00",
            uploader: "uploader1",
            rating: 4.5,
            pages: 3
        )
        if let label { manager.addLabel(label) }
        let info = DownloadInfo(gi, state: DownloadInfo.stateFinish, time: 1_700_000_000_000, label: label)
        manager.addDownload([info])

        let dir = try #require(manager.location.galleryDownloadDir(for: gi))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for i in 0 ..< 3 {
            let img = dir.appendingPathComponent(SpiderNaming.imageFilename(index: i, extension: ".jpg"))
            try FakeProvider.imageData(i).write(to: img)
        }
        try SpiderInfo(startPage: 1, gid: gid, token: gi.token, pages: 3)
            .write(to: dir.appendingPathComponent(SpiderNaming.spiderInfoFilename))

        var savedTags: GalleryTags?
        if !tags.isEmpty {
            let row = GalleryTags(gid: gid, namespacedTags: tags)
            try db.saveGalleryTags(row)
            savedTags = row
        }
        return (manager.downloadInfo(gid)!, dir, savedTags)
    }

    @Test func exportSingleCBZIsStoreModeAndRoundTripsIntoAnotherDevice() async throws {
        let translation = try makeTranslation()
        let dirsA = TestDirs()
        let dirsB = TestDirs()
        defer { dirsA.cleanup(); dirsB.cleanup() }

        let (dbA, managerA) = try makeManager(dirs: dirsA)
        let (dbB, managerB) = try makeManager(dirs: dirsB)

        let tags = ["artist:test artist", "female:glasses", "language:chinese"]
        let (infoA, dirA, tagsA) = try seedDownloadedGallery(
            manager: managerA, db: dbA, dirs: dirsA,
            gid: 555_001,
            title: "Spring Story",
            titleJpn: "春の物語",
            label: "精选",
            tags: tags
        )

        let options = CBZExportOptions(naming: .artistTitle, groupByLabel: true, preferJapaneseTitle: false, site: .ex)
        let filename = GalleryCBZExporter.recommendedFilename(for: infoA, tags: tagsA, options: options)
        #expect(filename == "[test artist] Spring Story.cbz")

        let outFile = dirsA.root.appendingPathComponent("exports/\(filename)")
        let written = try GalleryCBZExporter.exportItem(
            CBZExportItem(info: infoA, sourceURL: dirA, isArchive: false, tags: tagsA),
            to: outFile,
            options: options,
            translation: translation,
            tempDirectory: dirsA.temp
        )
        #expect(FileManager.default.fileExists(atPath: written.path))
        // 源目录也已同步写入伴生元数据
        #expect(GalleryMetadataWriter.hasSidecarMetadata(in: dirA))

        // 验证 ZIP 采用 STORE 无压缩模式且包含图片 + ComicInfo.xml + eh-metadata.json + .ehviewer
        let archive = try Archive(url: written, accessMode: .read)
        let entries = Array(archive)
        #expect(entries.allSatisfy { !$0.isCompressed })
        let paths = Set(entries.map(\.path))
        #expect(paths.contains("00000001.jpg"))
        #expect(paths.contains("00000003.jpg"))
        #expect(paths.contains(ComicInfo.filename))
        #expect(paths.contains(GallerySidecarMetadata.filename))
        #expect(paths.contains(SpiderNaming.spiderInfoFilename))

        // 模拟导入到另一台设备（Device B），完全离线恢复
        let restored = try await managerB.importArchive(written, copyInto: dirsB.root.appendingPathComponent("archive"))
        #expect(restored.gid == 555_001)
        #expect(restored.token == "tok5550010000")
        #expect(restored.title == "Spring Story")
        #expect(restored.titleJpn == "春の物語")
        #expect(restored.category == EhCategory.doujinshi.rawValue)
        #expect(restored.uploader == "uploader1")
        #expect(restored.rating == 4.5)
        #expect(restored.label == "精选")
        #expect(restored.archiveUri == nil) // 还原为原生下载项，而非本地压缩包
        #expect(restored.state == DownloadInfo.stateFinish)
        #expect(managerB.containLabel("精选"))

        // 验证标签已写入 Device B 的 Gallery_Tags，可直接本地标签搜索
        let restoredTags = try #require(try dbB.galleryTags(gids: [555_001]).first)
        #expect(Set(restoredTags.namespacedTags) == Set(tags))

        // 验证图片和 .ehviewer 进度均已解压就绪
        let dirB = try #require(managerB.downloadDirectory(for: 555_001))
        #expect(FileManager.default.fileExists(atPath: dirB.appendingPathComponent("00000002.jpg").path))
        #expect(SpiderInfo.read(contentsOf: dirB.appendingPathComponent(SpiderNaming.spiderInfoFilename))?.startPage == 1)

        // 重复导入自动跳过
        await #expect(throws: SpiderImportError.alreadyImported) {
            try await managerB.importArchive(written)
        }
    }

    @Test func batchExportGroupsByLabelAndImportsWholeFolder() async throws {
        let translation = try makeTranslation()
        let dirsA = TestDirs()
        let dirsB = TestDirs()
        defer { dirsA.cleanup(); dirsB.cleanup() }

        let (dbA, managerA) = try makeManager(dirs: dirsA)
        let (dbB, managerB) = try makeManager(dirs: dirsB)

        let g1 = try seedDownloadedGallery(
            manager: managerA, db: dbA, dirs: dirsA,
            gid: 700_001, title: "Alpha", label: "标签A", tags: ["artist:a1", "female:glasses"]
        )
        let g2 = try seedDownloadedGallery(
            manager: managerA, db: dbA, dirs: dirsA,
            gid: 700_002, title: "Beta", label: nil, tags: ["group:g2"]
        )

        let exportDir = dirsA.root.appendingPathComponent("batch-out", isDirectory: true)
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)

        let summary = await GalleryCBZExporter.exportBatch(
            items: [
                CBZExportItem(info: g1.0, sourceURL: g1.1, isArchive: false, tags: g1.2),
                CBZExportItem(info: g2.0, sourceURL: g2.1, isArchive: false, tags: g2.2),
            ],
            to: exportDir,
            options: CBZExportOptions(naming: .artistTitle, groupByLabel: true),
            translation: translation,
            tempDirectory: dirsA.temp
        )
        #expect(summary.exported == 2)
        #expect(summary.failures.isEmpty)
        #expect(FileManager.default.fileExists(atPath: exportDir.appendingPathComponent("标签A/[a1] Alpha.cbz").path))
        #expect(FileManager.default.fileExists(atPath: exportDir.appendingPathComponent("默认/[g2] Beta.cbz").path))

        // 把整个导出目录批量导入到 Device B
        let results = await managerB.importArchivesInFolder(exportDir)
        #expect(results.count == 2)
        #expect(managerB.downloadInfo(700_001)?.label == "标签A")
        #expect(managerB.downloadInfo(700_002)?.label == nil)
        #expect((try dbB.galleryTags(gids: [700_001]).first?.namespacedTags ?? []).contains("female:glasses"))
    }

    @Test func importsExternalComicInfoCBZWithTagsIntoLocalSearch() async throws {
        let dirs = TestDirs()
        defer { dirs.cleanup() }
        let (db, manager) = try makeManager(dirs: dirs)

        // 构造一个非 Eh 来源、仅含外部标准 ComicInfo.xml 的 .cbz
        let cbzURL = dirs.root.appendingPathComponent("external.cbz")
        let archive = try Archive(url: cbzURL, accessMode: .create)
        let img = FakeProvider.imageData(0)
        try archive.addEntry(with: "01.jpg", type: .file, uncompressedSize: Int64(img.count), compressionMethod: .none) { p, s in
            img.subdata(in: Int(p)..<min(Int(p) + s, img.count))
        }
        let xml = ComicInfo(
            title: "External Manga Vol.1",
            series: "My Series",
            writer: "External Author",
            genre: "Manga",
            tags: ["female:glasses", "slice of life"],
            languageISO: "zh"
        ).toXMLData()
        try archive.addEntry(with: ComicInfo.filename, type: .file, uncompressedSize: Int64(xml.count), compressionMethod: .none) { p, s in
            xml.subdata(in: Int(p)..<min(Int(p) + s, xml.count))
        }

        let archiveDir = dirs.root.appendingPathComponent("private-archive", isDirectory: true)
        let imported = try await manager.importArchive(cbzURL, copyInto: archiveDir)
        #expect(DownloadManager.isLocalArchive(imported))
        #expect(imported.title == "External Manga Vol.1")
        #expect(imported.uploader == "External Author")
        #expect(imported.category == EhCategory.manga.rawValue)

        let tags = try #require(try db.galleryTags(gids: [imported.gid]).first?.namespacedTags)
        #expect(tags.contains("female:glasses"))
        #expect(tags.contains("artist:External Author"))
        #expect(tags.contains("language:chinese"))

        // 验证 resolvedArchiveURL 路径回退
        var moved = imported
        moved.archiveUri = URL(fileURLWithPath: "/nonexistent/old-container/external.cbz").absoluteString
        let resolved = DownloadManager.resolvedArchiveURL(for: moved, archiveDirectory: archiveDir)
        #expect(resolved == archiveDir.appendingPathComponent("external.cbz"))
    }
}
