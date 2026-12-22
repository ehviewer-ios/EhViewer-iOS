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

    @Test func ambiguousDeleteMustKeepUnrelatedFolder() async throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        _ = try directory(f.dirs.download, name: "42-Forest")
        let other = f.dirs.download.appendingPathComponent("42-Forest-other-backup")
        try ImportTests().writeImages(other, count: 1)
        try SpiderInfo(gid: 42, token: "9999999999", pages: 1).write(to: other.appendingPathComponent(".ehviewer"))
        let unrelated = other.appendingPathComponent("memo.txt")
        try Data("keep".utf8).write(to: unrelated)
        f.manager.addDownload([DownloadInfo(gid: 42, token: token)])
        let check = await f.manager.checkDownloadFiles([42])
        try #require(check.first?.outcome == .conflict)
        try #require(f.db.downloadDirname(gid: 42) == nil)
        f.manager.deleteDownload(42, deleteFiles: true)
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
    }

    @Test func damagedExportMustNotBecomeComplete() async throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        let dir = f.dirs.download.appendingPathComponent("42-Forest")
        try ImportTests().writeImages(dir, count: 3)
        try SpiderInfo(gid: 42, token: token, pages: 3).write(to: dir.appendingPathComponent(".ehviewer"))
        // 模拟重启后 total 为 0，只能从 .ehviewer 得到原始页数。
        let row = DownloadInfo(gid: 42, token: token, title: "Forest", state: DownloadInfo.stateFinish)
        try f.db.saveDownload(row, dirname: dir.lastPathComponent)
        try GalleryMetadataWriter.write(info: row, tags: nil, pages: 3, to: dir)
        try FileManager.default.removeItem(at: dir.appendingPathComponent("00000002.jpg"))
        let summary = await GalleryCBZExporter.exportBatch(
            items: [CBZExportItem(info: row, sourceURL: dir)], to: f.dirs.root, tempDirectory: f.dirs.temp)
        #expect(summary.exported == 0)
        #expect(summary.failures.first?.contains("第 2 页") == true)
        #expect(GalleryMetadataWriter.read(in: dir).sidecar?.pages == 3)
    }

    @Test func exportUsesReaderPagesAndPreservesPageCount() throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        let dir = try directory(f.dirs.download, name: "42-Forest")
        for name in ["00000001.png", "00000003.jpg"] {
            try FakeProvider.imageData(8).write(to: dir.appendingPathComponent(name))
        }
        let row = DownloadInfo(gid: 42, token: token, title: "Forest", state: DownloadInfo.stateFinish)
        let file = f.dirs.root.appendingPathComponent("forest.cbz")
        try GalleryCBZExporter.exportItem(.init(info: row, sourceURL: dir), to: file, tempDirectory: f.dirs.temp)
        let snapshot = try DownloadManager.inspectArchiveMetadata(file)
        #expect(snapshot.imageCount == 2)
        #expect(snapshot.sidecar?.pages == 2)
        #expect(GalleryMetadataWriter.read(in: dir).sidecar?.pages == 2)
        let archive = try ArchiveSource.openArchive(file)
        let entries = ArchiveSource.imageEntryPaths(of: archive)
        #expect(entries.map(\.path) == ["00000001.jpg", "00000002.jpg"])
    }

    @Test func readBeforeDeleteDoesNotSelectOneOfTwoCopies() throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        let first = try directory(f.dirs.download, name: "42-Forest")
        let second = try directory(f.dirs.download, name: "42-Forest-backup")
        f.manager.addDownload([DownloadInfo(gid: 42, token: token)])
        _ = f.manager.downloadDirectory(for: 42)
        #expect(try f.db.downloadDirname(gid: 42) == nil)
        f.manager.deleteDownload(42, deleteFiles: true)
        #expect(FileManager.default.fileExists(atPath: first.path))
        #expect(FileManager.default.fileExists(atPath: second.path))
    }

    @Test(arguments: [false, true])
    func conflictedArchiveKeepsOriginalFiles(ambiguous: Bool) async throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        let info = GalleryInfo(gid: 42, token: token, title: "Forest", pages: 2)
        let dir = try directory(f.dirs.download, name: "42-Forest-backup")
        if ambiguous {
            _ = try directory(f.dirs.download, name: "42-Forest")
        } else {
            try SpiderInfo(gid: 42, token: "9999999999", pages: 2).write(to: dir.appendingPathComponent(".ehviewer"))
            try f.db.putDownloadDirname(gid: 42, dirname: dir.lastPathComponent)
        }
        let zip = f.dirs.root.appendingPathComponent("new.zip")
        try makeZip(at: zip, entries: [("1.jpg", FakeProvider.imageData(8)), ("2.jpg", FakeProvider.imageData(9))])
        await #expect(throws: DownloadConflict.self) {
            try await f.manager.importDownloadedArchive(zip: zip, galleryInfo: info, tempDirectory: f.dirs.temp)
        }
        #expect(try Data(contentsOf: dir.appendingPathComponent("00000001.jpg")) == FakeProvider.imageData(0))
        #expect(f.manager.downloadInfo(42) == nil)
    }

    @Test func incompleteNativeCBZCannotRenumberPages() async throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        let file = f.dirs.root.appendingPathComponent("forest.cbz")
        try makeZip(at: file, entries: [("00000001.jpg", FakeProvider.imageData(0)), ("00000003.jpg", FakeProvider.imageData(2)),
                                       (".ehviewer", SpiderInfo(gid: 42, token: token, pages: 3).textData())])
        await #expect(throws: DownloadConflict.self) { try await f.manager.importArchive(file) }
        #expect(f.manager.downloadInfo(42) == nil)
        #expect(try f.db.downloadDirname(gid: 42) == nil)
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test(arguments: [false, true])
    func incompleteArchiveMustNotReplaceExistingDownload(emptyPage: Bool) async throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        let dir = f.dirs.download.appendingPathComponent("42-Forest")
        try ImportTests().writeImages(dir, count: 3)
        try SpiderInfo(gid: 42, token: token, pages: 3).write(to: dir.appendingPathComponent(".ehviewer"))
        let info = GalleryInfo(gid: 42, token: token, title: "Forest", pages: 3)
        try f.manager.registerDirectory(DownloadInfo(info, state: DownloadInfo.stateFinish), dirname: dir.lastPathComponent)
        let zip = f.dirs.root.appendingPathComponent("short.zip")
        var entries = [("1.jpg", FakeProvider.imageData(9))]
        if emptyPage { entries += [("2.jpg", Data()), ("3.jpg", FakeProvider.imageData(8))] }
        try makeZip(at: zip, entries: entries)
        await #expect(throws: SpiderImportError.self) {
            try await f.manager.importDownloadedArchive(zip: zip, galleryInfo: info, tempDirectory: f.dirs.temp)
        }
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("00000003.jpg").path))
        #expect(try Data(contentsOf: dir.appendingPathComponent("00000001.jpg")) == FakeProvider.imageData(0))
    }

    @Test func completeArchiveReplacesPagesAndPreservesOtherFiles() async throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        let dir = try directory(f.dirs.download, name: "42-Forest")
        let info = GalleryInfo(gid: 42, token: token, title: "Forest", pages: 2)
        try f.manager.registerDirectory(DownloadInfo(info, state: DownloadInfo.stateFinish), dirname: dir.lastPathComponent)
        let note = dir.appendingPathComponent("memo.txt")
        try Data("keep".utf8).write(to: note)
        let zip = f.dirs.root.appendingPathComponent("full.zip")
        try makeZip(at: zip, entries: [("1.png", FakeProvider.imageData(8)), ("2.jpg", FakeProvider.imageData(9))])
        let result = try await f.manager.importDownloadedArchive(zip: zip, galleryInfo: info, tempDirectory: f.dirs.temp)
        #expect(result.finished == 2)
        #expect(try Data(contentsOf: note) == Data("keep".utf8))
        #expect(SpiderInfo.read(contentsOf: dir.appendingPathComponent(".ehviewer"))?.startPage == 1)
        #expect(f.manager.spiderInfoCache?.read(gid: 42)?.startPage == 1)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("00000001.jpg").path))
        #expect(try Data(contentsOf: dir.appendingPathComponent("00000001.png")) == FakeProvider.imageData(8))
    }

    @Test(arguments: [true, false])
    func archiveUsesMatchingCachedProgressWithinBounds(matching: Bool) async throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        let info = GalleryInfo(gid: 42, token: token, title: "Forest", pages: 2)
        f.manager.spiderInfoCache?.write(SpiderInfo(startPage: 6, gid: 42, token: matching ? token : "9999999999", pages: 7))
        let zip = f.dirs.root.appendingPathComponent("full.zip")
        try makeZip(at: zip, entries: [("1.jpg", FakeProvider.imageData(0)), ("2.jpg", FakeProvider.imageData(1))])
        try await f.manager.importDownloadedArchive(zip: zip, galleryInfo: info, tempDirectory: f.dirs.temp)
        let dir = try #require(f.manager.downloadDirectory(for: 42))
        #expect(SpiderInfo.read(contentsOf: dir.appendingPathComponent(".ehviewer"))?.startPage == (matching ? 1 : 0))
    }

    @Test func failedRegistrationMustLeaveImportRetryable() async throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        let file = f.dirs.root.appendingPathComponent("forest.cbz")
        try makeZip(at: file, entries: [("1.jpg", FakeProvider.imageData(0)),
                                         (".ehviewer", SpiderInfo(gid: 42, token: token, pages: 1).textData())])
        try await f.db.writer.write { db in
            try db.execute(sql: """
            CREATE TRIGGER fail_once BEFORE INSERT ON DOWNLOADS
            BEGIN SELECT RAISE(ABORT, 'offline write failure'); END
            """)
        }
        await #expect(throws: (any Error).self) { try await f.manager.importArchive(file) }
        try #require(f.db.downloadInfo(gid: 42) == nil)
        try await f.db.writer.write { try $0.execute(sql: "DROP TRIGGER fail_once") }
        // 以直接重试成功为准，不限制临时目录或缓存的内部处理方式。
        let retry = try await f.manager.importArchive(file)
        #expect(retry.state == DownloadInfo.stateFinish)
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

    @Test func databaseMergeOnlyRecoversUniqueArchiveNames() async throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        let old = try EhDatabase.inMemory()
        let previous = f.dirs.root.appendingPathComponent("previous")
        let current = f.dirs.root.appendingPathComponent("archive")
        try FileManager.default.createDirectory(at: current, withIntermediateDirectories: true)
        for (gid, name) in [(41, "forest.cbz"), (42, "lake.cbz")] {
            let row = DownloadInfo(gid: Int64(gid), token: "", title: name, state: DownloadInfo.stateFinish,
                                   archiveUri: previous.appendingPathComponent(name).absoluteString)
            try old.putDownloadInfo(row)
            try makeZip(at: current.appendingPathComponent(name), entries: [("1.jpg", FakeProvider.imageData(gid))])
        }
        let owner = DownloadInfo(gid: 43, token: "", title: "Forest", state: DownloadInfo.stateFinish,
                                 archiveUri: current.appendingPathComponent("forest.cbz").absoluteString)
        try f.db.putDownloadInfo(owner)
        let file = f.dirs.root.appendingPathComponent("previous.db")
        try old.exportDatabase(to: file)
        try f.db.importDatabase(from: file)
        f.manager.reloadFromDatabase()
        // 只检查新合并的记录，也必须考虑原库中未选中的文件所有者。
        let checks = await f.manager.checkDownloadFiles([41, 42], archiveDirectory: current)
        #expect(checks.first { $0.gid == 41 }?.outcome == .conflict)
        #expect(checks.first { $0.gid == 42 }?.outcome == .existing)
        #expect(f.manager.downloadInfo(43)?.archiveUri == owner.archiveUri)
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
