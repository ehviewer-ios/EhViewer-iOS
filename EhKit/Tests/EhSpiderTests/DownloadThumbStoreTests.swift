import EhCore
import EhStorage
import Foundation
import Testing
import ZIPFoundation
@testable import EhSpider

@Suite struct DownloadThumbStoreTests {
    private static let jpegSample = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01])
    private static let pngSample = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D])
    private static let gifSample = Data("GIF89a\u{01}\u{00}\u{01}\u{00}\u{00}\u{00}".utf8)
    private static let webpSample = Data("RIFF\u{10}\u{00}\u{00}\u{00}WEBPVP8 ".utf8)
    private static let avifSample = Data([0x00, 0x00, 0x00, 0x1C, 0x66, 0x74, 0x79, 0x70, 0x61, 0x76, 0x69, 0x66])
    private static let heicSample = Data([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70, 0x68, 0x65, 0x69, 0x63])

    @Test func validImageFormatsWriteAndRead() throws {
        let dirs = TestDirs()
        defer { dirs.cleanup() }
        let galleryDir = dirs.download.appendingPathComponent("1001-Sample", isDirectory: true)
        try FileManager.default.createDirectory(at: galleryDir, withIntermediateDirectories: true)
        let thumbURL = DownloadThumbStore.thumbURL(in: galleryDir)

        #expect(thumbURL.lastPathComponent == ".thumb")
        #expect(!DownloadThumbStore.hasValidThumb(in: galleryDir))
        #expect(DownloadThumbStore.readValidData(at: thumbURL) == nil)

        for sample in [Self.jpegSample, Self.pngSample, Self.gifSample, Self.webpSample, Self.avifSample, Self.heicSample] {
            #expect(DownloadThumbStore.isValidImageData(sample))
            #expect(DownloadThumbStore.writeIfValid(sample, to: thumbURL))
            #expect(DownloadThumbStore.hasValidThumb(in: galleryDir))
            #expect(DownloadThumbStore.readValidData(at: thumbURL) == sample)
        }
    }

    @Test func invalidPayloadsRejectedAndCorruptFileIgnored() throws {
        let dirs = TestDirs()
        defer { dirs.cleanup() }
        let galleryDir = dirs.download.appendingPathComponent("1002-Invalid", isDirectory: true)
        try FileManager.default.createDirectory(at: galleryDir, withIntermediateDirectories: true)
        let thumbURL = DownloadThumbStore.thumbURL(in: galleryDir)

        let badPayloads = [
            Data(),
            Data("<!DOCTYPE html><html><body>503</body></html>".utf8),
            Data("{\"error\":\"forbidden\"}".utf8),
            Data([0x00, 0x01, 0x02, 0x03]),
        ]
        for bad in badPayloads {
            #expect(!DownloadThumbStore.isValidImageData(bad))
            #expect(!DownloadThumbStore.writeIfValid(bad, to: thumbURL))
            #expect(!FileManager.default.fileExists(atPath: thumbURL.path))
        }

        // 若磁盘上残留 0 字节或损坏的 .thumb，应视为无效，允许重新从远端拉取并覆写
        try Data("<html>broken</html>".utf8).write(to: thumbURL)
        #expect(!DownloadThumbStore.hasValidThumb(in: galleryDir))
        #expect(DownloadThumbStore.readValidData(at: thumbURL) == nil)

        #expect(DownloadThumbStore.writeIfValid(Self.jpegSample, to: thumbURL))
        #expect(DownloadThumbStore.hasValidThumb(in: galleryDir))
        #expect(DownloadThumbStore.readValidData(at: thumbURL) == Self.jpegSample)
    }

    @Test func writeRefusesToCreateMissingGalleryDirectory() {
        let dirs = TestDirs()
        defer { dirs.cleanup() }
        let missingDir = dirs.download.appendingPathComponent("1003-Missing", isDirectory: true)
        let thumbURL = DownloadThumbStore.thumbURL(in: missingDir)

        #expect(!DownloadThumbStore.writeIfValid(Self.jpegSample, to: thumbURL))
        #expect(!FileManager.default.fileExists(atPath: missingDir.path))
    }

    @Test func resolveThumbURLRespectsDatabaseAndDirectoryState() throws {
        let dirs = TestDirs()
        defer { dirs.cleanup() }
        let db = try EhDatabase.inMemory()
        let location = DownloadLocation(root: dirs.download, database: db)

        // 1. 不在 DOWNLOADS 表中的画廊，即使磁盘有同名目录也返回 nil（不触发目录扫描/不误写）
        let orphanDir = dirs.download.appendingPathComponent("2001-Orphan", isDirectory: true)
        try FileManager.default.createDirectory(at: orphanDir, withIntermediateDirectories: true)
        #expect(DownloadThumbStore.resolveThumbURL(gid: 2001, location: location, database: db) == nil)

        // 2. 在 DOWNLOADS 表中但尚未建目录时返回 nil
        let pendingInfo = DownloadInfo(
            GalleryInfo(gid: 2002, token: "tok2002", title: "Pending", thumb: "https://ehgt.org/t/2002.jpg"),
            state: DownloadInfo.stateWait,
            time: 100
        )
        try db.putDownloadInfo(pendingInfo)
        try db.putDownloadDirname(gid: 2002, dirname: "2002-Pending")
        #expect(DownloadThumbStore.resolveThumbURL(gid: 2002, location: location, database: db) == nil)

        // 3. 目录存在后正常解析为 <dir>/.thumb
        let pendingDir = dirs.download.appendingPathComponent("2002-Pending", isDirectory: true)
        try FileManager.default.createDirectory(at: pendingDir, withIntermediateDirectories: true)
        let resolved = DownloadThumbStore.resolveThumbURL(gid: 2002, location: location, database: db)
        #expect(resolved?.standardizedFileURL == pendingDir.appendingPathComponent(".thumb").standardizedFileURL)

        // 4. 本地导入压缩包（archiveUri 非 local-album:）返回 nil
        let archiveInfo = DownloadInfo(
            GalleryInfo(gid: 2003, token: "", title: "LocalZip"),
            state: DownloadInfo.stateFinish,
            time: 200,
            archiveUri: "file:///tmp/local.cbz"
        )
        try db.putDownloadInfo(archiveInfo)
        #expect(DownloadThumbStore.resolveThumbURL(gid: 2003, location: location, database: db) == nil)
    }

    @Test func persistedThumbCompatibleWithCBZRedundancyAndTransfer() throws {
        let dirs = TestDirs()
        defer { dirs.cleanup() }
        let db = try EhDatabase.inMemory()
        let gid: Int64 = 3001
        let gi = GalleryInfo(gid: gid, token: "tok3001abcd", title: "ThumbCompat", pages: 2)
        let info = DownloadInfo(gi, state: DownloadInfo.stateFinish, time: 1_700_000_000_000)

        let dir = dirs.download.appendingPathComponent("3001-ThumbCompat", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FakeProvider.imageData(0).write(to: dir.appendingPathComponent("00000001.jpg"))
        try FakeProvider.imageData(1).write(to: dir.appendingPathComponent("00000002.jpg"))
        try SpiderInfo(startPage: 0, gid: gid, token: gi.token, pages: 2)
            .write(to: dir.appendingPathComponent(SpiderNaming.spiderInfoFilename))
        #expect(DownloadThumbStore.writeIfValid(Self.jpegSample, to: DownloadThumbStore.thumbURL(in: dir)))

        // 1. 页序与 CBZ 导出必须忽略 .thumb，不能把封面塞成正文页
        let ordered = GalleryMetadataWriter.orderedImageFiles(in: dir)
        #expect(ordered.map(\.lastPathComponent) == ["00000001.jpg", "00000002.jpg"])

        let cbzURL = dirs.root.appendingPathComponent("out.cbz")
        try GalleryCBZExporter.exportItem(CBZExportItem(info: info, sourceURL: dir), to: cbzURL)
        let archive = try Archive(url: cbzURL, accessMode: .read)
        let entryNames = archive.map(\.path)
        #expect(!entryNames.contains(".thumb"))
        #expect(entryNames.contains("00000001.jpg"))
        #expect(entryNames.contains("00000002.jpg"))

        // 2. Wi-Fi 互传目录扫描包含 .thumb，跨设备迁移可直接带走封面
        let transferFiles = WiFiDownloadMigration.scanGalleryDir(dir).map(\.name)
        #expect(transferFiles.contains(".thumb"))

        // 3. 冗余目录清理白名单允许 .thumb，不误判为未知用户文件
        let candidates = try RedundantDownload.candidates(in: dirs.download, database: db, excluding: [])
        #expect(candidates.count == 1)
        #expect(candidates.first?.gid == gid)
    }
}
