import Foundation
import EhCore
import EhStorage

/// 对应 Android DownloadListInfosExecutor。索引由下载页持有，避免在主线程拆分、规范化标签。
actor DownloadSearch {
    struct Request: Equatable, Sendable {
        var text: String
        var label: DownloadLabelFilter
        var state: DownloadStateFilter
        var category: Int?
        var sort: DownloadSortOrder
        var japanese: Bool
        var records: Int
        var tags: Int
        var sizes: Int

        func hasSameFilters(as other: Self) -> Bool {
            text == other.text && state == other.state && category == other.category && label == other.label
                && sort == other.sort && japanese == other.japanese
        }
    }

    private struct Entry {
        let title: String?
        let japanese: String?
        let uploader: String?
        let label: String?
        let tags: [String]
        let prepared: LocalGallerySearch.Prepared

        init(_ info: DownloadInfo, tags: [String]) {
            title = info.title
            japanese = info.titleJpn
            uploader = info.uploader
            label = info.label
            self.tags = tags
            prepared = .init(.init(titles: [info.title, info.titleJpn].compactMap { $0 },
                                   uploader: info.uploader, label: info.label, tags: tags))
        }

        func matches(_ info: DownloadInfo, tags: [String]) -> Bool {
            title == info.title && japanese == info.titleJpn && uploader == info.uploader && label == info.label && self.tags == tags
        }
    }

    private var cache: [Int64: Entry] = [:]

    func run(_ request: Request, order: [Int64], infos: [Int64: DownloadInfo],
             tags: [Int64: [String]], sizes: [Int64: Int64]) throws -> [Int64] {
        let query = LocalGallerySearch(request.text)
        var matches: [DownloadInfo] = []
        for gid in cache.keys where infos[gid] == nil { cache.removeValue(forKey: gid) }
        for gid in order {
            try Task.checkCancellation()
            guard let info = infos[gid], request.label.matches(info), request.state.matches(info),
                  request.category == nil || request.category == info.category else { continue }
            if !query.isEmpty {
                let values = tags[gid] ?? []
                if cache[gid]?.matches(info, tags: values) != true { cache[gid] = Entry(info, tags: values) }
                guard let entry = cache[gid], query.matches(entry.prepared) else { continue }
            }
            matches.append(info)
        }
        try Task.checkCancellation()
        return request.sort.sorted(matches, title: { $0.galleryInfo.suitableTitle(preferJapanese: request.japanese) },
                                   size: { sizes[$0] }).map(\.gid)
    }
}
