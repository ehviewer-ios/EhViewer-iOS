import Foundation
import Testing
@testable import EhStorage

@Suite struct DownloadStorageMigratorTests {
    private func makeTempRoot() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ehstorage-migrator-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeSettings() -> EhSettings {
        let suite = "ehstorage.migrator.\(UUID().uuidString)"
        let settings = EhSettings(suiteName: suite)!
        return settings
    }

    @Test func freshInstallDefaultsToHiddenWithoutCreatingDocumentsFolder() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let dirs = AppDirectories(root: root)
        let db = try EhDatabase.inMemory()
        let settings = makeSettings()

        let isLegacyVisible = DownloadStorageMigrator.initializePrivacyDefaultIfNeeded(
            settings: settings, directories: dirs, database: db
        )
        #expect(isLegacyVisible == false)
        #expect(settings.hideDownloadFiles == true)
        #expect(settings.storagePrivacyInitialized == true)
        // 不应意外创建 Documents/download
        #expect(!FileManager.default.fileExists(atPath: dirs.publicDownloadDirURL.path))
    }

    @Test func legacyInstallKeepsPublicVisibleUntilUserMigrates() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let dirs = AppDirectories(root: root)
        let db = try EhDatabase.inMemory()
        let settings = makeSettings()

        // 模拟老版本：Documents/download 里已有画廊
        let oldGallery = dirs.publicDownloadDirURL.appendingPathComponent("123-Legacy", isDirectory: true)
        try FileManager.default.createDirectory(at: oldGallery, withIntermediateDirectories: true)
        try Data("img".utf8).write(to: oldGallery.appendingPathComponent("00000001.jpg"))

        let isLegacyVisible = DownloadStorageMigrator.initializePrivacyDefaultIfNeeded(
            settings: settings, directories: dirs, database: db
        )
        #expect(isLegacyVisible == true)
        #expect(settings.hideDownloadFiles == false)
        #expect(settings.storagePrivacyInitialized == true)
        // 老文件仍在原位
        #expect(FileManager.default.fileExists(atPath: oldGallery.appendingPathComponent("00000001.jpg").path))
    }

    @Test func migratesDownloadsArchivesAndRewritesURIsBothWays() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let dirs = AppDirectories(root: root)
        let db = try EhDatabase.inMemory()

        // 准备公开目录里的画廊 + 导入的压缩包
        let g1 = dirs.publicDownloadDirURL.appendingPathComponent("100-GalleryOne", isDirectory: true)
        try FileManager.default.createDirectory(at: g1, withIntermediateDirectories: true)
        try Data("jpg1".utf8).write(to: g1.appendingPathComponent("00000001.jpg"))

        try FileManager.default.createDirectory(at: dirs.publicArchiveDirURL, withIntermediateDirectories: true)
        let oldZip = dirs.publicArchiveDirURL.appendingPathComponent("book.cbz")
        try Data("zip".utf8).write(to: oldZip)

        let info = DownloadInfo(gid: 999, token: "", title: "book", state: DownloadInfo.stateFinish,
                                time: 1, archiveUri: oldZip.absoluteString)
        try db.putDownloadInfo(info)

        // 迁入私有目录
        let toPrivate = try DownloadStorageMigrator.migrate(directories: dirs, database: db, toHidden: true)
        #expect(toPrivate.movedDownloads == 1)
        #expect(toPrivate.movedArchives == 1)
        #expect(toPrivate.updatedArchiveURIs == 1)
        #expect(toPrivate.skippedConflicts == 0)

        #expect(!FileManager.default.fileExists(atPath: dirs.publicDownloadDirURL.path))
        #expect(!FileManager.default.fileExists(atPath: dirs.publicArchiveDirURL.path))
        #expect(FileManager.default.fileExists(
            atPath: dirs.privateDownloadDirURL.appendingPathComponent("100-GalleryOne/00000001.jpg").path
        ))
        let newZip = dirs.privateArchiveDirURL.appendingPathComponent("book.cbz")
        #expect(FileManager.default.fileExists(atPath: newZip.path))
        let updated = try #require(try db.downloadInfo(gid: 999))
        #expect(updated.archiveUri == newZip.standardizedFileURL.absoluteString || updated.archiveUri == newZip.absoluteString)

        // 再迁回公开目录
        let toPublic = try DownloadStorageMigrator.migrate(directories: dirs, database: db, toHidden: false)
        #expect(toPublic.movedDownloads == 1)
        #expect(toPublic.movedArchives == 1)
        #expect(toPublic.updatedArchiveURIs == 1)
        #expect(FileManager.default.fileExists(
            atPath: dirs.publicDownloadDirURL.appendingPathComponent("100-GalleryOne/00000001.jpg").path
        ))
        #expect(FileManager.default.fileExists(atPath: oldZip.path))
    }

    @Test func archiveConflictPreservesRecordsAndAllFiles() throws {
        for hidden in [true, false] {
            let root = try makeTempRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let dirs = AppDirectories(root: root)
            let db = try EhDatabase.inMemory()
            let source = try #require(dirs.archiveDir(hidden: !hidden)).appendingPathComponent("book.cbz")
            let other = try #require(dirs.archiveDir(hidden: hidden)).appendingPathComponent("book.cbz")
            let gallery = try #require(dirs.downloadDir(hidden: !hidden)).appendingPathComponent("42-Forest")
            try FileManager.default.createDirectory(at: gallery, withIntermediateDirectories: true)
            try Data([1]).write(to: source)
            try Data([2]).write(to: other)
            try db.putDownloadInfo(DownloadInfo(gid: 7, archiveUri: source.absoluteString))
            let result = try DownloadStorageMigrator.migrate(directories: dirs, database: db, toHidden: hidden)
            #expect(result == .init(skippedConflicts: 1))
            #expect(try db.downloadInfo(gid: 7)?.archiveUri == source.absoluteString)
            #expect(try Data(contentsOf: source) == Data([1]))
            #expect(try Data(contentsOf: other) == Data([2]))
            #expect(FileManager.default.fileExists(atPath: gallery.path))
        }
    }

    @Test func databaseFailureRollsBackBothDirectories() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let dirs = AppDirectories(root: root)
        let db = try EhDatabase.inMemory()
        let book = try #require(dirs.publicArchiveDir).appendingPathComponent("book.cbz")
        let file = try #require(dirs.defaultDownloadDir).appendingPathComponent("data")
        try Data([1]).write(to: book)
        try Data([2]).write(to: file)
        // 让路径更新在真正写库时失败，验证文件与数据库都能回滚。
        try db.putDownloadInfo(DownloadInfo(gid: 7, archiveUri: book.absoluteString))
        try db.writer.write {
            try $0.execute(sql: """
                CREATE TRIGGER reject_move BEFORE UPDATE ON DOWNLOADS
                BEGIN SELECT RAISE(ABORT, 'write failed'); END
                """)
        }
        #expect(throws: (any Error).self) {
            try DownloadStorageMigrator.migrate(directories: dirs, database: db, toHidden: true)
        }
        #expect(try db.downloadInfo(gid: 7)?.archiveUri == book.absoluteString)
        #expect(try Data(contentsOf: book) == Data([1]))
        #expect(try Data(contentsOf: file) == Data([2]))
    }

    @Test func stopsBeforeMovingAnyItemOnConflict() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let dirs = AppDirectories(root: root)
        let db = try EhDatabase.inMemory()

        // 源和目标都有 100-Same，源另有 200-New
        let srcSame = dirs.publicDownloadDirURL.appendingPathComponent("100-Same", isDirectory: true)
        let srcNew = dirs.publicDownloadDirURL.appendingPathComponent("200-New", isDirectory: true)
        let dstSame = dirs.privateDownloadDirURL.appendingPathComponent("100-Same", isDirectory: true)
        try FileManager.default.createDirectory(at: srcSame, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: srcNew, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dstSame, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: srcSame.appendingPathComponent("00000001.jpg"))
        try Data("new".utf8).write(to: srcNew.appendingPathComponent("00000001.jpg"))
        try Data("keep".utf8).write(to: dstSame.appendingPathComponent("00000001.jpg"))

        let res = try DownloadStorageMigrator.migrate(directories: dirs, database: db, toHidden: true)
        #expect(res.movedDownloads == 0)
        #expect(res.skippedConflicts == 1)
        #expect(try Data(contentsOf: dstSame.appendingPathComponent("00000001.jpg")) == Data("keep".utf8))
        #expect(FileManager.default.fileExists(
            atPath: srcNew.appendingPathComponent("00000001.jpg").path
        ))
    }
}
