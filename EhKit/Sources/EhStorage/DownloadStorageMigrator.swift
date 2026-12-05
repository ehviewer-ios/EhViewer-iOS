import Foundation

/// 下载存储可见性初始化（选项 A）与私有/公开目录间的安全搬迁。
///
/// - **全新安装**：默认隐藏（`Application Support/download` + `archive`，排除 iCloud 备份）；
/// - **老版本升级**：检测到 `Documents/download` 或 `Documents/archive` 已有文件（或数据库已有下载项）时，
///   首次启动先保持可见，由用户一键点击“移至私有存储”再执行搬迁；
/// - **目录搬迁**：同 APFS 卷内优先整目录 `moveItem`（O(1) 瞬时、零双倍空间），若目标目录已有内容则逐项合并，
///   并同步更新数据库中 `DOWNLOADS.ARCHIVE_URI` 的路径。
public enum DownloadStorageMigrator {
    public struct MigrationResult: Sendable, Equatable {
        /// 搬移的画廊目录 / 子项数
        public var movedDownloads: Int = 0
        /// 搬移的导入压缩包数
        public var movedArchives: Int = 0
        /// 更新的数据库 ARCHIVE_URI 条数
        public var updatedArchiveURIs: Int = 0
        /// 因目标已存在同名项而跳过的条目数（不覆盖已有数据）
        public var skippedConflicts: Int = 0

        public init(movedDownloads: Int = 0, movedArchives: Int = 0,
                    updatedArchiveURIs: Int = 0, skippedConflicts: Int = 0) {
            self.movedDownloads = movedDownloads
            self.movedArchives = movedArchives
            self.updatedArchiveURIs = updatedArchiveURIs
            self.skippedConflicts = skippedConflicts
        }
    }

    /// 选项 A 初始化：仅在尚未初始化时执行一次。
    /// 返回是否判定为“已有旧版可见下载数据”（此时会保持可见，UI 可展示一键迁入私有存储提示条）。
    @discardableResult
    public static func initializePrivacyDefaultIfNeeded(
        settings: EhSettings,
        directories: AppDirectories,
        database: EhDatabase,
        fileManager: FileManager = .default
    ) -> Bool {
        guard !settings.storagePrivacyInitialized else {
            return !settings.hideDownloadFiles
        }
        let hasLegacyPublicFiles = directoryHasEntries(directories.publicDownloadDirURL, fileManager: fileManager)
            || directoryHasEntries(directories.publicArchiveDirURL, fileManager: fileManager)
        let hasPrivateFiles = directoryHasEntries(directories.privateDownloadDirURL, fileManager: fileManager)
            || directoryHasEntries(directories.privateArchiveDirURL, fileManager: fileManager)
        let hasExistingDownloads = ((try? database.allDownloadInfo().isEmpty) == false)

        if hasLegacyPublicFiles || (hasExistingDownloads && !hasPrivateFiles) {
            // 老版本升级：先保持在“文件”App 中可见，避免用户误以为下载丢失
            settings.hideDownloadFiles = false
            settings.storagePrivacyInitialized = true
            return true
        } else {
            // 全新安装（或已在私有目录）：默认隐藏
            settings.hideDownloadFiles = true
            settings.storagePrivacyInitialized = true
            return false
        }
    }

    /// 在公开目录（`Documents`）与私有目录（`Application Support`）之间安全搬迁 `download/` 和 `archive/`。
    /// 调用前上层应先暂停正在进行的下载任务。
    @discardableResult
    public static func migrate(
        directories: AppDirectories,
        database: EhDatabase,
        toHidden: Bool,
        fileManager: FileManager = .default
    ) throws -> MigrationResult {
        var result = MigrationResult()

        let srcDownload = toHidden ? directories.publicDownloadDirURL : directories.privateDownloadDirURL
        let dstDownload = toHidden ? directories.privateDownloadDirURL : directories.publicDownloadDirURL
        let srcArchive = toHidden ? directories.publicArchiveDirURL : directories.privateArchiveDirURL
        let dstArchive = toHidden ? directories.privateArchiveDirURL : directories.publicArchiveDirURL

        let dlMoved = try moveOrMergeDirectory(from: srcDownload, to: dstDownload, fileManager: fileManager)
        result.movedDownloads = dlMoved.moved
        result.skippedConflicts += dlMoved.conflicts

        let arMoved = try moveOrMergeDirectory(from: srcArchive, to: dstArchive, fileManager: fileManager)
        result.movedArchives = arMoved.moved
        result.skippedConflicts += arMoved.conflicts

        // 确保目标下载目录存在；迁入私有存储时标记排除系统备份
        _ = AppDirectories.ensure(dstDownload, fileManager: fileManager)
        if toHidden {
            AppDirectories.setExcludedFromBackup(dstDownload, excluded: true)
            if fileManager.fileExists(atPath: dstArchive.path) {
                AppDirectories.setExcludedFromBackup(dstArchive, excluded: true)
            }
        } else {
            AppDirectories.setExcludedFromBackup(dstDownload, excluded: false)
            if fileManager.fileExists(atPath: dstArchive.path) {
                AppDirectories.setExcludedFromBackup(dstArchive, excluded: false)
            }
        }

        // 同步改写数据库中指向旧 archive 目录的 ARCHIVE_URI
        result.updatedArchiveURIs = rewriteArchiveURIs(
            database: database,
            oldArchiveDir: srcArchive,
            newArchiveDir: dstArchive
        )

        return result
    }

    /// 优先整目录原子 moveItem（APFS 同卷 O(1)）；若目标目录已有内容则逐项合并。
    private static func moveOrMergeDirectory(
        from src: URL,
        to dst: URL,
        fileManager: FileManager
    ) throws -> (moved: Int, conflicts: Int) {
        var srcIsDir: ObjCBool = false
        guard fileManager.fileExists(atPath: src.path, isDirectory: &srcIsDir), srcIsDir.boolValue else {
            return (0, 0)
        }
        let srcEntries = visibleEntries(in: src, fileManager: fileManager)
        if srcEntries.isEmpty {
            try? fileManager.removeItem(at: src)
            return (0, 0)
        }

        try fileManager.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)

        var dstIsDir: ObjCBool = false
        let dstExists = fileManager.fileExists(atPath: dst.path, isDirectory: &dstIsDir)

        if !dstExists {
            try fileManager.moveItem(at: src, to: dst)
            return (srcEntries.count, 0)
        }

        if dstIsDir.boolValue, visibleEntries(in: dst, fileManager: fileManager).isEmpty {
            try? fileManager.removeItem(at: dst)
            if !fileManager.fileExists(atPath: dst.path) {
                try fileManager.moveItem(at: src, to: dst)
                return (srcEntries.count, 0)
            }
        }

        // 目标目录非空：逐个子项搬迁，遇同名跳过保留目标端已有文件
        var moved = 0
        var conflicts = 0
        for item in srcEntries {
            let target = dst.appendingPathComponent(item.lastPathComponent)
            if fileManager.fileExists(atPath: target.path) {
                conflicts += 1
                continue
            }
            try fileManager.moveItem(at: item, to: target)
            moved += 1
        }
        if visibleEntries(in: src, fileManager: fileManager).isEmpty {
            try? fileManager.removeItem(at: src)
        }
        return (moved, conflicts)
    }

    private static func rewriteArchiveURIs(
        database: EhDatabase,
        oldArchiveDir: URL,
        newArchiveDir: URL
    ) -> Int {
        guard let all = try? database.allDownloadInfo() else { return 0 }
        let oldPrefix = standardizedPrefix(oldArchiveDir)
        var updated = 0
        for var info in all {
            guard let uri = info.archiveUri,
                  !uri.hasPrefix("local-album:"),
                  let url = URL(string: uri),
                  url.isFileURL else { continue }
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(oldPrefix) else { continue }
            let relative = String(path.dropFirst(oldPrefix.count))
            guard !relative.isEmpty else { continue }
            let newURL = newArchiveDir.appendingPathComponent(relative)
            info.archiveUri = newURL.absoluteString
            if (try? database.putDownloadInfo(info)) != nil {
                updated += 1
            }
        }
        return updated
    }

    private static func standardizedPrefix(_ dir: URL) -> String {
        let p = dir.standardizedFileURL.path
        return p.hasSuffix("/") ? p : p + "/"
    }

    private static func directoryHasEntries(_ dir: URL, fileManager: FileManager) -> Bool {
        !visibleEntries(in: dir, fileManager: fileManager).isEmpty
    }

    private static func visibleEntries(in dir: URL, fileManager: FileManager) -> [URL] {
        guard let items = try? fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return []
        }
        return items.filter { $0.lastPathComponent != ".DS_Store" }
    }
}
