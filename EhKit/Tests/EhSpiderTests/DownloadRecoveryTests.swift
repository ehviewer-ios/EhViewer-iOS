import Foundation
import Testing
@testable import EhSpider

/// 对应 Android RestoreDownloadPreference。仅生成临时目录及压缩包。
@Suite @MainActor struct DownloadRecoveryTests {
    private let token = "0123456789"

    private func directory(_ root: URL, name: String, gid: Int64 = 42, pages: Int = 2) throws -> URL {
        let dir = root.appendingPathComponent(name, isDirectory: true)
        try ImportTests().writeImages(dir, count: 2)
        try SpiderInfo(startPage: 1, gid: gid, token: token, pages: pages).write(to: dir.appendingPathComponent(".ehviewer"))
        return dir
    }

    @Test func reportsMissingPartialConflictAndFailureInOneScan() async throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        for gid: Int64 in 41...45 {
            try f.db.putDownloadInfo(.init(gid: gid, token: token, state: DownloadInfo.stateFinish))
        }
        f.manager.reloadFromDatabase()
        _ = try directory(f.dirs.download, name: "42-Album", pages: 3)
        _ = try directory(f.dirs.download, name: "43-First", gid: 43)
        _ = try directory(f.dirs.download, name: "43-Second", gid: 43)
        _ = try directory(f.dirs.download, name: "44-Mismatch", gid: 42)
        try ImportTests().writeImages(f.dirs.download.appendingPathComponent("45-Invalid"), count: 1)
        let report = await f.manager.checkDownloadFiles([41, 42, 43, 44, 45])
        let result = Dictionary(uniqueKeysWithValues: report.map { ($0.gid, $0.outcome) })
        #expect(result == [41: .missing, 42: .missing, 43: .conflict, 44: .conflict, 45: .failed])
        #expect(f.manager.downloadInfo(42)?.finished == 2)
        #expect(report.first { $0.gid == 42 }?.detail.contains("缺第 3 页") == true)
        #expect(try f.db.downloadDirname(gid: 43) == nil)
        #expect(!report.contains { $0.detail.contains(token) })
    }

    @Test func missingPagesSkipEmptyDuplicateAndOutOfRangeFiles() throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        let dir = try directory(f.dirs.download, name: "42-Album", pages: 20)
        try Data().write(to: dir.appendingPathComponent("00000001.jpg"))
        for name in ["00000002.png", "00000004.jpg", "00000022.jpg"] {
            try FakeProvider.imageData(1).write(to: dir.appendingPathComponent(name))
        }
        let summary = try DownloadManager.downloadPageSummary(in: dir, total: 20)
        #expect(summary.finished == 2)
        #expect(summary.missing == [1, 3, 5, 6, 7, 8, 9, 10, 11, 12])
    }

    @Test func explicitChoiceKeepsMappingAndOtherDirectories() async throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        try f.db.saveDownload(.init(gid: 42, token: token, title: "Saved", time: 17, label: "Travel"), dirname: "42-Old")
        f.manager.reloadFromDatabase()
        let a = try directory(f.dirs.download, name: "42-A")
        let b = try directory(f.dirs.download, name: "42-B")
        let item = try await f.manager.relinkDownload(42, to: b, archiveDirectory: nil)
        #expect(item.label == "Travel" && item.time == 17 && item.title == "Saved")
        #expect(item.state == DownloadInfo.stateFinish && item.finished == 2)
        #expect(try f.db.downloadDirname(gid: 42) == "42-B")
        #expect(FileManager.default.fileExists(atPath: a.path))
        #expect(await f.manager.checkDownloadFiles([42]).first?.outcome == .existing)
    }

    @Test func relinkCopiesOnlyVerifiedPagesAndPreservesSource() async throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        f.manager.addDownload([DownloadInfo(gid: 42, token: token)])
        let source = try directory(f.dirs.root, name: "external")
        try Data([1]).write(to: source.appendingPathComponent("notes.txt"))
        let info = try await f.manager.relinkDownload(42, to: source, archiveDirectory: nil)
        let dir = try #require(f.manager.downloadDirectory(for: 42))
        #expect(info.state == DownloadInfo.stateFinish)
        #expect(try DownloadManager.downloadedPages(in: source, total: 2) == 2)
        #expect(try DownloadManager.downloadedPages(in: dir, total: 2) == 2)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("notes.txt").path))
    }

    @Test func wrongIdentityAndLinkDoNotChangeOriginal() async throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        let old = try directory(f.dirs.download, name: "42-Original")
        try f.db.saveDownload(.init(gid: 42, token: token), dirname: old.lastPathComponent)
        f.manager.reloadFromDatabase()
        let wrong = try directory(f.dirs.root, name: "external", gid: 43)
        let link = f.dirs.download.appendingPathComponent("42-Link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: old)
        for invalid in [link, wrong] {
            await #expect(throws: DownloadConflict.self) { try await f.manager.relinkDownload(42, to: invalid, archiveDirectory: nil) }
        }
        #expect(try f.db.downloadDirname(gid: 42) == "42-Original")
        #expect(try DownloadManager.downloadedPages(in: old, total: 2) == 2)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.dirs.download.path).count == 2)
    }

    @Test func failedDownloadsCanBeRepairedWithoutLosingFailureState() async throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        try f.db.putDownloadInfo(.init(gid: 42, token: token, state: DownloadInfo.stateFailed))
        f.manager.reloadFromDatabase()
        let dir = try directory(f.dirs.download, name: "42-Partial", pages: 3)
        #expect(await f.manager.checkDownloadFiles([42]).first?.outcome == .missing)
        #expect(f.manager.downloadState(42) == DownloadInfo.stateFailed)
        try FakeProvider.imageData(2).write(to: dir.appendingPathComponent("00000003.jpg"))
        #expect(await f.manager.checkDownloadFiles([42]).first?.outcome == .repaired)
        #expect(try f.db.downloadInfo(gid: 42)?.state == DownloadInfo.stateFinish)
    }

    @Test func rejectsMetadataLinksAndDifferentToken() async throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        f.manager.addDownload([DownloadInfo(gid: 42, token: token)])
        let external = try directory(f.dirs.root, name: "external")
        let dir = try directory(f.dirs.download, name: "42-Album")
        let path = dir.appendingPathComponent(".ehviewer")
        try FileManager.default.removeItem(at: path)
        try FileManager.default.createSymbolicLink(at: path, withDestinationURL: external.appendingPathComponent(".ehviewer"))
        #expect(await f.manager.checkDownloadFiles([42]).first?.outcome == .conflict)
        try FileManager.default.removeItem(at: path)
        try SpiderInfo(gid: 42, token: "fedcba9876", pages: 2).write(to: path)
        #expect(await f.manager.checkDownloadFiles([42]).first?.outcome == .conflict)
        #expect(try f.db.downloadDirname(gid: 42) == nil)
    }

    @Test func databaseFailureRollsBackRelinkCopy() async throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        f.manager.addDownload([DownloadInfo(gid: 42, token: token)])
        let old = f.manager.downloadInfo(42)
        let source = try directory(f.dirs.root, name: "external")
        try await f.db.writer.write { try $0.execute(sql: "DROP TABLE DOWNLOAD_DIRNAME") }
        await #expect(throws: (any Error).self) {
            try await f.manager.relinkDownload(42, to: source, archiveDirectory: nil)
        }
        #expect(f.manager.downloadInfo(42) == old)
        #expect(try f.db.downloadInfo(gid: 42)?.state == old?.state)
        #expect(try DownloadManager.downloadedPages(in: source, total: 2) == 2)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.dirs.download.path).isEmpty)
    }

    @Test func opensVerifiedSidecarOffline() async throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        let dir = f.dirs.download.appendingPathComponent("42-Album")
        try ImportTests().writeImages(dir, count: 2)
        let row = DownloadInfo(gid: 42, token: token, title: "Forest")
        try GalleryMetadataWriter.write(info: row, tags: nil, pages: 2, to: dir)
        try f.db.saveDownload(row, dirname: dir.lastPathComponent)
        let provider = FakeProvider(pages: 10)
        let loader = GalleryLoader(galleryInfo: row.galleryInfo, environment: f.dirs.environment(provider, database: f.db))
        let events = loader.events
        await loader.start()
        await loader.request(0)
        let loaded = await collect(events) { event, _ in
            if case .pageLoaded(0, _, _) = event { return true }
            return false
        }
        #expect(loaded != nil)
        #expect(await loader.pageCount == 2)
        #expect(provider.with { $0.previewCalls }.isEmpty)
        #expect(provider.with { $0.downloads }.isEmpty)
        await loader.stop()
    }

    @Test func avifArchiveKeepsExtensionDuringImportAndRepair() async throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        let file = f.dirs.root.appendingPathComponent("Landscape.cbz")
        let bytes = Data([0, 0, 0, 28]) + Data("ftypavif".utf8)
        #expect(ImageFiles.sniffExtension(bytes) == ".avif")
        #expect(ImageFiles.sniffExtension(Data([0, 0, 0, 28]) + Data("ftypavis".utf8)) == ".avif")
        try makeZip(at: file, entries: [("1.AVIF", bytes),
                                      (".ehviewer", SpiderInfo(gid: 42, token: token, pages: 1).textData())])
        let info = try await f.manager.importArchive(file)
        let dir = try #require(f.manager.downloadDirectory(for: info.gid))
        #expect(try Data(contentsOf: dir.appendingPathComponent("00000001.avif")) == bytes)
        #expect(await f.manager.checkDownloadFiles([42]).first?.outcome == .existing)
        try FileManager.default.removeItem(at: dir)
        #expect(await f.manager.checkDownloadFiles([42]).first?.outcome == .missing)
        try await f.manager.relinkDownload(42, to: file, archiveDirectory: nil)
        #expect(await f.manager.checkDownloadFiles([42]).first?.outcome == .existing)
    }

    @Test func brokenArchiveIsNotReportedAsPresent() async throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        let file = f.dirs.root.appendingPathComponent("local.cbz")
        try makeZip(at: file, entries: [("1.jpg", FakeProvider.imageData(1))])
        let local = try await f.manager.importArchive(file)
        #expect(await f.manager.checkDownloadFiles([local.gid]).first?.outcome == .existing)
        try Data("invalid".utf8).write(to: file)
        #expect(await f.manager.checkDownloadFiles([local.gid]).first?.outcome == .failed)
        try FileManager.default.removeItem(at: file)
        #expect(await f.manager.checkDownloadFiles([local.gid]).first?.outcome == .missing)
    }

    @Test func relinkArchives() async throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        let file = f.dirs.root.appendingPathComponent("travel.cbz")
        try makeZip(at: file, entries: [("1.jpg", FakeProvider.imageData(1))])
        let local = try await f.manager.importArchive(file)
        let copy = try await f.manager.relinkDownload(local.gid, to: file, archiveDirectory: f.dirs.root)
        #expect(copy.gid == local.gid && copy.archiveUri != local.archiveUri)
        #expect(try f.db.downloadInfo(gid: local.gid)?.archiveUri == copy.archiveUri)
        f.manager.addDownload([DownloadInfo(gid: 42, token: token)])
        await #expect(throws: DownloadConflict.self) { try await f.manager.relinkDownload(42, to: file, archiveDirectory: nil) }
        let zip = f.dirs.root.appendingPathComponent("forest.cbz")
        try makeZip(at: zip, entries: [("1.jpg", FakeProvider.imageData(1)),
                                      (".ehviewer", SpiderInfo(gid: 42, token: token, pages: 1).textData())])
        let native = try await f.manager.relinkDownload(42, to: zip, archiveDirectory: nil)
        #expect(native.finished == 1 && native.gid == 42)
        #expect(f.manager.downloadDirectory(for: 42) != nil)
    }
}
