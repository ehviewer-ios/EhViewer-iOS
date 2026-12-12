import Foundation
import GRDB

/// 下载存储可见性初始化（选项 A）与私有/公开目录间的安全搬迁。
///
/// - **全新安装**：默认隐藏（`Application Support/download` + `archive`，排除 iCloud 备份）；
/// - **老版本升级**：检测到 `Documents/download` 或 `Documents/archive` 已有文件（或数据库已有下载项）时，
///   首次启动先保持可见，由用户一键点击“移至私有存储”再执行搬迁；
/// - **目录搬迁**：同 APFS 卷内优先整目录 `moveItem`（O(1) 瞬时、零双倍空间），先检查两个目录的所有冲突，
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

        // 两个目录先一起预检。任意冲突都不能切换根目录，否则未搬迁的下载将不可见。
        let downloads = try Plan(from: srcDownload, to: dstDownload, fileManager: fileManager)
        let archives = try Plan(from: srcArchive, to: dstArchive, fileManager: fileManager)
        result.skippedConflicts = downloads.conflicts + archives.conflicts
        guard result.skippedConflicts == 0 else { return result }

        // 必须在源文件仍存在时规范化。Apple 平台的 /var 与 /private/var 在移动后可能不再等价。
        let sourcePaths = Set(archives.entries.map { $0.standardizedFileURL.path })
        let updates = try database.dbQueue.read { db in
            try DownloadInfo.filter(Column("ARCHIVE_URI") != nil).fetchAll(db).compactMap { info -> (Int64, String, String)? in
                guard let uri = info.archiveUri, let url = URL(string: uri), url.isFileURL,
                      sourcePaths.contains(url.standardizedFileURL.path) else { return nil }
                return (info.gid, uri, dstArchive.appendingPathComponent(url.lastPathComponent).absoluteString)
            }
        }
        var moved: [(source: URL, target: URL)] = []
        do {
            for plan in [downloads, archives] where !plan.entries.isEmpty {
                try fileManager.createDirectory(at: plan.target.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
                for (source, target) in plan.moves {
                    try fileManager.moveItem(at: source, to: target)
                    moved.append((source, target))
                }
            }
            try fileManager.createDirectory(at: dstDownload, withIntermediateDirectories: true)
            for plan in [downloads, archives] {
                // 预检后若有其他写入，不报告迁移成功。
                guard try entries(in: plan.source, fileManager: fileManager).isEmpty else {
                    throw MigrationError.sourceChanged
                }
            }
            // 只改实际搬走的压缩包。用一个事务提交，不重写其他下载字段或状态。
            result.updatedArchiveURIs = try database.dbQueue.write { db in
                for (gid, oldURI, newURI) in updates {
                    try db.execute(sql: "UPDATE DOWNLOADS SET ARCHIVE_URI = ? WHERE GID = ? AND ARCHIVE_URI = ?",
                                   arguments: [newURI, gid, oldURI])
                    guard db.changesCount == 1 else { throw MigrationError.sourceChanged }
                }
                return updates.count
            }
        } catch {
            var incomplete = false
            for (source, target) in moved.reversed() {
                do { try fileManager.moveItem(at: target, to: source) }
                catch { incomplete = true }
            }
            if incomplete { throw MigrationError.rollbackIncomplete }
            throw error
        }
        result.movedDownloads = downloads.entries.count
        result.movedArchives = archives.entries.count
        for directory in [dstDownload, dstArchive] where fileManager.fileExists(atPath: directory.path) {
            AppDirectories.setExcludedFromBackup(directory, excluded: toHidden)
        }
        return result
    }

    public enum MigrationError: LocalizedError {
        case conflicts(Int), sourceChanged, rollbackIncomplete, unavailable, busy

        public var errorDescription: String? {
            switch self {
            case let .conflicts(n): return "发现 \(n) 个同名项目，未迁移。请先备份并处理同名文件。"
            case .sourceChanged: return "迁移期间目录有变化，请检查下载文件后重试。"
            case .rollbackIncomplete: return "部分文件未能移回。请保留两处文件，核对后再操作。"
            case .unavailable: return "数据库不可用，无法迁移下载。"
            case .busy: return "下载目录正在使用，请暂停下载或等操作完成后重试。"
            }
        }
    }

    private struct Plan {
        let source: URL
        let target: URL
        let entries: [URL]
        let conflicts: Int
        let moves: [(URL, URL)]

        init(from source: URL, to target: URL, fileManager fm: FileManager) throws {
            self.source = source
            self.target = target
            let items = try DownloadStorageMigrator.entries(in: source, fileManager: fm)
            entries = items
            let existing = try DownloadStorageMigrator.entries(in: target, fileManager: fm)
            let names = Set(existing.map(\.lastPathComponent))
            conflicts = items.filter {
                names.contains($0.lastPathComponent)
                    || fm.fileExists(atPath: target.appendingPathComponent($0.lastPathComponent).path)
            }.count
            if fm.fileExists(atPath: target.path) {
                moves = items.map { ($0, target.appendingPathComponent($0.lastPathComponent)) }
            } else {
                moves = [(source, target)]
            }
        }
    }

    private static func directoryHasEntries(_ dir: URL, fileManager: FileManager) -> Bool {
        // 无法枚举时保守处理，避免将旧版公开数据误判为不存在。
        (try? !entries(in: dir, fileManager: fileManager).isEmpty) ?? true
    }

    private static func entries(in dir: URL, fileManager fm: FileManager) throws -> [URL] {
        do {
            let attributes = try fm.attributesOfItem(atPath: dir.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                throw CocoaError(.fileReadUnknown)
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
        return try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent != ".DS_Store" }
    }
}
