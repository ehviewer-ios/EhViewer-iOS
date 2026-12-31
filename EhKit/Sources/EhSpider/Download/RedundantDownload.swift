import Foundation
import EhCore
import EhStorage

/// 对应 Android CleanRedundancyPreference。仅接受身份可验证、或明确登记为孤儿映射且无未知文件的画廊目录。
public struct RedundantDownload: Sendable, Equatable, Identifiable {
    public let id: URL
    public let gid: Int64
    public let bytes: Int64
    private let modified: Date?
    private let token: String?

    public static func candidates(in root: URL, database: EhDatabase,
                                  excluding known: Set<Int64>) throws -> [Self] {
        let fm = FileManager.default
        let protected = known.union(try database.allDownloadInfo().map(\.gid))
        let names = try database.referencedDownloadDirectories()
        let orphanMap = try orphanDirnameMap(database: database, excluding: protected)
        let entries = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        var result: [Self] = []
        for url in entries where !names.contains(url.lastPathComponent) {
            if let item = try inspect(url, excluding: protected, orphanMap: orphanMap) { result.append(item) }
        }
        return result.sorted { $0.id.lastPathComponent < $1.id.lastPathComponent }
    }

    private static func orphanDirnameMap(database: EhDatabase, excluding protected: Set<Int64>) throws -> [Int64: String] {
        Dictionary(
            (try database.orphanDownloadDirnames(excluding: protected)).compactMap { row -> (Int64, String)? in
                guard let name = row.dirname, !name.isEmpty else { return nil }
                return (row.gid, name)
            },
            uniquingKeysWith: { a, _ in a }
        )
    }

    private static func inspect(_ url: URL, excluding protected: Set<Int64>,
                                orphanMap: [Int64: String]) throws -> Self? {
        let name = url.lastPathComponent
        guard let dash = name.firstIndex(of: "-"), let gid = Int64(name[..<dash]), gid > 0,
              name.hasPrefix(SpiderNaming.downloadDirnamePrefix(gid: gid)), !protected.contains(gid) else { return nil }
        let directory = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey])
        guard directory.isDirectory == true, directory.isSymbolicLink != true else { return nil }
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        let files = try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys))
        let metadata: Set<String> = [
            SpiderNaming.spiderInfoFilename, GallerySidecarMetadata.filename,
            ComicInfo.filename, DownloadManager.thumbFilename, ".DS_Store",
        ]
        var bytes: Int64 = 0
        for file in files {
            let values = try file.resourceValues(forKeys: keys)
            let fileName = file.lastPathComponent
            let isTemp = fileName.hasPrefix(".tmp-") || fileName.hasSuffix(".tmp")
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  metadata.contains(fileName)
                    || SpiderNaming.imageIndex(fromFilename: fileName) != nil
                    || isTemp else { return nil }
            bytes += Int64(values.fileSize ?? 0)
        }
        let header = url.appendingPathComponent(SpiderNaming.spiderInfoFilename)
        if let info = SpiderInfo.read(contentsOf: header, includePTokens: false) {
            guard info.gid == gid, info.pages > 0, let token = info.token,
                  !token.isEmpty, token != DownloadManager.localToken else { return nil }
            return Self(id: url.standardizedFileURL, gid: gid, bytes: bytes,
                        modified: directory.contentModificationDate, token: token)
        }
        // 未写出 .ehviewer 的中途取消残片：仅当 DOWNLOAD_DIRNAME 明确映射到本目录且不含未知文件时允许清理
        guard orphanMap[gid] == name, DownloadManager.isRemovableUnfinishedDirectory(url) else { return nil }
        return Self(id: url.standardizedFileURL, gid: gid, bytes: bytes,
                    modified: directory.contentModificationDate, token: nil)
    }

    /// 只处理已确认且未变化的候选项。新入库、变更目录和读取失败都不得当成冗余。删除目录时同步清除孤儿 `DOWNLOAD_DIRNAME`。
    public static func remove(_ approved: [Self], in root: URL, database: EhDatabase,
                              excluding known: Set<Int64>) throws -> Int {
        let protected = known.union(try database.allDownloadInfo().map(\.gid))
        let names = try database.referencedDownloadDirectories()
        let orphanMap = try orphanDirnameMap(database: database, excluding: protected)
        var removed = 0
        for item in approved {
            let url = root.appendingPathComponent(item.id.lastPathComponent, isDirectory: true)
            guard url.standardizedFileURL == item.id.standardizedFileURL,
                  !names.contains(url.lastPathComponent),
                  try inspect(url, excluding: protected, orphanMap: orphanMap) == item,
                  try !database.containDownloadInfo(gid: item.gid) else { continue }
            try FileManager.default.removeItem(at: url)
            try? database.removeDownloadDirname(gid: item.gid)
            removed += 1
        }
        return removed
    }

    /// 孤儿目录映射条数（存在于 `DOWNLOAD_DIRNAME` 但不在 `DOWNLOADS` 与 `known` 中）。
    public static func orphanDirnameCount(database: EhDatabase, excluding known: Set<Int64>) throws -> Int {
        try database.orphanDownloadDirnames(excluding: known).count
    }

    /// 清理全部孤儿目录映射（仅删除 `DOWNLOAD_DIRNAME` 中无对应下载记录的行，不触碰磁盘文件）。
    @discardableResult
    public static func cleanOrphanDirnames(database: EhDatabase, excluding known: Set<Int64>) throws -> Int {
        try database.removeOrphanDownloadDirnames(excluding: known)
    }
}
