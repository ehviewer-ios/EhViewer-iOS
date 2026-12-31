import Foundation
import Testing
@testable import EhSpider

/// 目录维护、数据库合并与普通压缩包的离线回归。所有文件都在单次测试的临时目录中。
@MainActor
@Suite struct DownloadSafetyTests {
    private let token = "0123456789"

    private func gallery(_ root: URL, _ name: String = "42-Forest", gid: Int64 = 42) throws -> URL {
        let dir = root.appendingPathComponent(name, isDirectory: true)
        try ImportTests().writeImages(dir, count: 2)
        try SpiderInfo(gid: gid, token: token, pages: 2).write(to: dir.appendingPathComponent(".ehviewer"))
        return dir
    }

    @Test func cleanupOnlyRemovesVerifiedAndApprovedDirectories() throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        let root = f.dirs.download
        let fm = FileManager.default
        let memo = root.appendingPathComponent("2026-notes.txt")
        try Data([1]).write(to: memo)
        let orphan = try gallery(root)
        let other = try gallery(root, "43-Mismatched")
        let mixed = try gallery(root, "44-Mixed", gid: 44)
        try Data([2]).write(to: mixed.appendingPathComponent("notes.txt"))
        let symlink = root.appendingPathComponent("45-Link")
        let external = try gallery(f.dirs.root, "45-Other", gid: 45)
        try fm.createSymbolicLink(at: symlink, withDestinationURL: external)
        let blank = root.appendingPathComponent("46-Unrelated")
        try fm.createDirectory(at: blank, withIntermediateDirectories: true)
        let mapped = try gallery(root, "47-Mapped", gid: 47)
        try f.db.saveDownload(DownloadInfo(gid: 147), dirname: "47-Mapped")
        let approved = try RedundantDownload.candidates(in: root, database: f.db, excluding: [])
        #expect(approved.map(\.gid) == [42])
        let later = try gallery(root, "48-New", gid: 48)
        #expect(try RedundantDownload.remove(approved, in: root, database: f.db, excluding: []) == 1)
        #expect(!fm.fileExists(atPath: orphan.path))
        for item in [memo, other, mixed, symlink, external, blank, mapped, later] {
            #expect(fm.fileExists(atPath: item.path))
        }
    }

    @Test func cleanupRechecksFilesAndDatabase() throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        let root = f.dirs.download
        let changed = try gallery(root)
        let kept = try gallery(root, "43-New", gid: 43)
        let approved = try RedundantDownload.candidates(in: root, database: f.db, excluding: [])
        #expect(approved.count == 2)
        try Data([1]).write(to: changed.appendingPathComponent("memo.txt"))
        try f.db.putDownloadInfo(DownloadInfo(gid: 43))
        #expect(try RedundantDownload.remove(approved, in: root, database: f.db, excluding: []) == 0)
        // 模拟目录映射表损坏，保持数据库连接有效。
        try f.db.writer.write { try $0.execute(sql: "DROP TABLE DOWNLOAD_DIRNAME") }
        #expect(throws: (any Error).self) {
            try RedundantDownload.remove(approved, in: root, database: f.db, excluding: [])
        }
        #expect(FileManager.default.fileExists(atPath: kept.path))
        #expect(FileManager.default.fileExists(atPath: changed.path))
    }

    @Test(arguments: [true, false])
    func databaseAndFilesInEitherOrder(databaseFirst: Bool) async throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        let src = try EhDatabase.inMemory()
        let dbURL = f.dirs.root.appendingPathComponent("source.db")
        let row = DownloadInfo(gid: 42, token: token, title: "Original", state: DownloadInfo.stateFinish,
                               time: 1234, label: "Trips")
        try src.saveDownload(row, dirname: "42-Old")
        try src.exportDatabase(to: dbURL)
        let dir = try gallery(f.dirs.root.appendingPathComponent("external"))
        func mergeDatabase() throws {
            try f.db.importDatabase(from: dbURL)
            f.manager.reloadFromDatabase()
        }
        if databaseFirst {
            try mergeDatabase()
            await f.manager.reconcileDownloadFiles([42])
            #expect(f.manager.downloadState(42) == DownloadInfo.stateNone)
        }
        let batch = await f.manager.importDownloadRoot(dir.deletingLastPathComponent())
        let entry = try #require(batch.first)
        _ = try entry.get()
        if !databaseFirst { try mergeDatabase() }
        let download = try #require(f.manager.downloadDirectory(for: 42))
        #expect(try Data(contentsOf: download.appendingPathComponent("00000002.jpg")) == FakeProvider.imageData(1))
        #expect(f.manager.downloadState(42) == DownloadInfo.stateFinish)
        #expect(try f.db.downloadDirname(gid: 42) == "42-Forest")
        if databaseFirst {
            #expect(f.manager.downloadInfo(42)?.label == "Trips")
            #expect(f.manager.downloadInfo(42)?.title == "Original")
            #expect(f.manager.downloadInfo(42)?.time == 1234)
        }
        await #expect(throws: SpiderImportError.alreadyImported) { try await f.manager.importFolder(dir) }
        #expect(f.manager.order == [42])
    }

    @Test func directoryReceivedAfterListRepairsSavedState() async throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        let dir = try gallery(f.dirs.download)
        try f.db.saveDownload(DownloadInfo(gid: 42, token: token), dirname: dir.lastPathComponent)
        f.manager.reloadFromDatabase()
        #expect(await f.manager.reconcileDownloadFiles([42]) == 1)
        #expect(try f.db.downloadInfo(gid: 42)?.state == DownloadInfo.stateFinish)
        #expect(await f.manager.reconcileDownloadFiles([42]) == 0)
    }

    @Test func repairMissingOrStaleDirectoryMapping() async throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        try f.db.putDownloadInfo(DownloadInfo(gid: 42, token: token, state: DownloadInfo.stateFinish))
        f.manager.reloadFromDatabase()
        await f.manager.reconcileDownloadFiles([42])
        #expect(f.manager.downloadState(42) == DownloadInfo.stateNone)
        try f.db.putDownloadDirname(gid: 42, dirname: "42-Old")
        let dir = try gallery(f.dirs.download)
        #expect(await f.manager.reconcileDownloadFiles([42]) == 1)
        #expect(try f.db.downloadDirname(gid: 42) == dir.lastPathComponent)
        #expect(f.manager.downloadState(42) == DownloadInfo.stateFinish)
    }

    @Test func unknownPageCountStaysIncomplete() async throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        let dir = f.dirs.root.appendingPathComponent("42-Forest")
        try ImportTests().writeImages(dir, count: 1)
        try ComicInfo(web: "https://e-hentai.org/g/42/0123456789/")
            .toXMLData().write(to: dir.appendingPathComponent(ComicInfo.filename))
        let info = try await f.manager.importFolder(dir)
        #expect(info.gid == 42 && info.state == DownloadInfo.stateNone)
        #expect(info.total == 0 && info.finished == 1)
    }

    @Test func mismatchedTokenNeverReplacesRecord() async throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        f.manager.addDownload([DownloadInfo(gid: 42, token: "9876543210")])
        let input = try gallery(f.dirs.root)
        await #expect(throws: SpiderImportError.self) { try await f.manager.importFolder(input) }
        #expect(f.manager.downloadInfo(42)?.token == "9876543210")
        #expect(f.manager.downloadDirectory(for: 42) == nil)
        #expect(FileManager.default.fileExists(atPath: input.path))
    }

    @Test func databaseFirstAlsoAcceptsNativeCBZ() async throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        let row = DownloadInfo(gid: 42, token: token, title: "Saved", state: DownloadInfo.stateFinish, label: "Trips")
        f.manager.addDownload([row])
        let zip = f.dirs.root.appendingPathComponent("forest.cbz")
        try makeZip(at: zip, entries: [("1.jpg", FakeProvider.imageData(0)),
                                      (".ehviewer", SpiderInfo(gid: 42, token: token, pages: 1).textData())])
        let info = try await f.manager.importArchive(zip)
        #expect(info.label == "Trips" && info.title == "Saved" && info.finished == 1)
        #expect(f.manager.downloadDirectory(for: 42) != nil)
        await #expect(throws: SpiderImportError.alreadyImported) { try await f.manager.importArchive(zip) }
    }

    @Test func pageCountIgnoresOutOfRangeDuplicateAndEmptyFiles() throws {
        let dirs = TestDirs()
        defer { dirs.cleanup() }
        let dir = try gallery(dirs.download)
        try Data().write(to: dir.appendingPathComponent("00000002.jpg"))
        for file in ["00000001.png", "00000003.jpg"] {
            try FakeProvider.imageData(1).write(to: dir.appendingPathComponent(file))
        }
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("00000002.gif"),
                                                withIntermediateDirectories: true)
        #expect(try DownloadManager.downloadedPages(in: dir, total: 2) == 1)
    }

    @Test func archiveProgressSurvivesRelocationAndCanBeReset() async throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        let file = f.dirs.root.appendingPathComponent("book.cbz")
        try makeZip(at: file, entries: [("1.jpg", FakeProvider.imageData(0)), ("2.jpg", FakeProvider.imageData(1))])
        let gid = try await f.manager.importArchive(file).gid
        let cache = try #require(f.manager.spiderInfoCache)
        let first = ArchiveSource(archiveURL: file, startPageStore: cache, gid: gid)
        await first.start()
        await first.putStartPage(1)
        await first.close()
        let newFile = f.dirs.root.appendingPathComponent("relocated.cbz")
        try FileManager.default.moveItem(at: file, to: newFile)
        let second = ArchiveSource(archiveURL: newFile, startPageStore: cache, gid: gid)
        await second.start()
        #expect(await second.startPage() == 1)
        await f.manager.resetAllReadingProgress()
        #expect(await second.startPage() == 0)
        await second.putStartPage(1)
        await second.close()
        f.manager.deleteDownload(gid)
        #expect(cache.read(gid: gid) == nil)
    }

    @Test func cleanupRemovesDownloadDirnameMappedUnfinishedOrphanAndStandaloneMappings() throws {
        let f = try ImportTests.Fixture()
        defer { f.dirs.cleanup() }
        let root = f.dirs.download
        let fm = FileManager.default

        // 1. 正常孤儿目录 + 孤儿 DOWNLOAD_DIRNAME 映射
        let normalOrphan = try gallery(root, "51-Orphan", gid: 51)
        try f.db.putDownloadDirname(gid: 51, dirname: normalOrphan.lastPathComponent)

        // 2. 中途取消未写出 .ehviewer 的已映射孤儿目录
        let unfinished = root.appendingPathComponent("52-Unfinished", isDirectory: true)
        try fm.createDirectory(at: unfinished, withIntermediateDirectories: true)
        try FakeProvider.imageData(0).write(to: unfinished.appendingPathComponent("00000001.jpg"))
        try f.db.putDownloadDirname(gid: 52, dirname: unfinished.lastPathComponent)

        // 3. 仅有数据库残留映射（磁盘目录已不存在）
        try f.db.putDownloadDirname(gid: 53, dirname: "53-Dangling")

        // 4. 活跃下载目录与映射受保护
        let activeDir = try gallery(root, "54-Active", gid: 54)
        try f.db.saveDownload(DownloadInfo(gid: 54, token: token), dirname: activeDir.lastPathComponent)

        let candidates = try RedundantDownload.candidates(in: root, database: f.db, excluding: [])
        #expect(candidates.map(\.gid) == [51, 52])
        #expect(try RedundantDownload.orphanDirnameCount(database: f.db, excluding: []) == 3)

        let removedDirs = try RedundantDownload.remove(candidates, in: root, database: f.db, excluding: [])
        #expect(removedDirs == 2)
        #expect(!fm.fileExists(atPath: normalOrphan.path))
        #expect(!fm.fileExists(atPath: unfinished.path))
        #expect(try f.db.downloadDirname(gid: 51) == nil)
        #expect(try f.db.downloadDirname(gid: 52) == nil)

        let removedMappings = try RedundantDownload.cleanOrphanDirnames(database: f.db, excluding: [])
        #expect(removedMappings == 1)
        #expect(try f.db.downloadDirname(gid: 53) == nil)
        #expect(try f.db.downloadDirname(gid: 54) == activeDir.lastPathComponent)
        #expect(fm.fileExists(atPath: activeDir.path))
    }
}
