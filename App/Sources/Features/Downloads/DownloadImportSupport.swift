import Foundation
import UniformTypeIdentifiers
import EhStorage
import EhSpider

/// 本地导入类型。对应 Android 菜单 import_local_archive / import_local_album + 数据迁移的下载目录导入
enum DownloadImportKind: String, Identifiable {
    /// zip / cbz 压缩包（可多选）
    case archive
    /// 图片文件夹，或含 `.ehviewer` 的 Android 下载目录中的单个画廊
    case folder
    /// 整个 Android 下载根目录（EhViewer/download）
    case downloadRoot

    var id: String { rawValue }

    var contentTypes: [UTType] {
        switch self {
        case .archive:
            return [.zip] + ["cbz"].compactMap { UTType(filenameExtension: $0) }
        case .folder, .downloadRoot:
            return [.folder]
        }
    }

    var allowsMultipleSelection: Bool { self != .downloadRoot }
}

/// 执行导入（访问安全作用域资源）。对应 `DownloadArchiveImporter` / `DownloadAlbumImporter`
@MainActor
enum DownloadImporter {
    static func run(_ kind: DownloadImportKind, urls: [URL], label: String?, model: AppModel) async -> [DownloadCheck] {
        guard !model.isMigratingDownloads, model.startupError == nil else {
            return [.init(.failed, name: "下载目录不可用，请稍后再导入")]
        }
        let manager = model.downloads
        var known = Set(manager.order)
        var checks: [DownloadCheck] = []
        func record(_ file: URL, _ result: Result<DownloadInfo, Error>) {
            let name = file.lastPathComponent
            switch result {
            case .success(let info):
                checks.append(.init(info, success: known.insert(info.gid).inserted ? .added : .repaired))
            case .failure(SpiderImportError.alreadyImported):
                checks.append(.init(.existing, name: name))
            case .failure(SpiderImportError.conflict(let reason)):
                checks.append(.init(.conflict, name: name, detail: reason))
            case .failure(let error as DownloadConflict):
                checks.append(.init(.conflict, name: name, detail: error.reason))
            case .failure(let error):
                checks.append(.init(.failed, name: name, detail: error.localizedDescription))
            }
        }
        let archiveDir = DownloadDisplay.importedArchiveDirectory(model)
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                switch kind {
                case .archive:
                    record(url, .success(try await manager.importArchive(url, copyInto: archiveDir, label: label)))
                case .folder:
                    let bundle = await Task.detached { DownloadManager.isArchiveBundleFolder(url) }.value
                    if bundle {
                        _ = await manager.importArchivesInFolder(url, copyInto: archiveDir, label: label, onItem: record)
                    } else {
                        record(url, .success(try await manager.importFolder(url, label: label)))
                    }
                case .downloadRoot:
                    _ = await manager.importDownloadRoot(url, label: label, onItem: record)
                }
            } catch { record(url, .failure(error)) }
        }
        if checks.contains(where: { $0.gid != nil }) { model.downloadTags.refresh(model) }
        return checks
    }

    /// 删除下载项；deleteFiles 时一并删除导入时复制进当前归档目录（私有或公开）的压缩包
    static func delete(_ gids: [Int64], deleteFiles: Bool, model: AppModel) {
        var copies: [URL] = []
        if deleteFiles {
            let candidateDirs = [
                model.directories.privateArchiveDirURL.standardizedFileURL.path,
                model.directories.publicArchiveDirURL.standardizedFileURL.path,
            ]
            for gid in gids {
                guard let info = model.downloads.downloadInfo(gid),
                      let u = DownloadDisplay.resolvedArchiveURL(info, model: model) else { continue }
                let path = u.standardizedFileURL.path
                if candidateDirs.contains(where: { path.hasPrefix($0 + "/") }) {
                    copies.append(u)
                }
            }
        }
        if gids.count == 1, let gid = gids.first {
            model.deleteDownload(gid: gid, deleteFiles: deleteFiles)
        } else {
            model.downloads.deleteRangeDownload(gids, deleteFiles: deleteFiles)
        }
        for u in copies { try? FileManager.default.removeItem(at: u) }
    }
}
