import Foundation

/// 对应 Android GalleryMultiPageViewerParser。保留数组原下标，坏项不会使后面的页码错位。
public enum GalleryMultiPageViewerParser {
    private static let imageList = Regex2(#"\bvar\s+imagelist\s*=\s*(\[.*?\])\s*;"#, options: .dotMatchesLineSeparators)

    public static func parsePTokens(_ html: String) -> [Int: String] {
        guard let json = imageList.firstMatch(in: html)?[1],
              let list = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [Any],
              list.count <= SpiderInfo.maxPages else { return [:] }
        var result: [Int: String] = [:]
        for (index, entry) in list.enumerated() {
            guard let fields = entry as? [String: Any], let token = fields["k"] as? String,
                  token.utf8.count == 10, token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
            else { continue }
            result[index] = token
        }
        return result
    }
}
