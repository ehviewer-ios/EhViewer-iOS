import Foundation
import SwiftSoup

/// 归档下载（archiver.php）。对应 Android `parser/ArchiveParser`，
/// 以及 `EhEngine.downloadArchive / downloadArchiver` 中内联的解析逻辑
public enum ArchiveParser {
    public struct Result: Codable, Sendable, Hashable {
        /// 表单参数 or（H@H 下载 / 归档下载需要）
        public var paramOr: String
        public var archiveList: [ArchiveItem]
        public init(paramOr: String = "", archiveList: [ArchiveItem] = []) {
            self.paramOr = paramOr
            self.archiveList = archiveList
        }
    }

    /// Java 原式中属性间为单个空格；这里放宽为 `\\s+`，以兼容格式化过的页面
    static let patternForm = Regex2("<form\\s+id=\"hathdl_form\"\\s+action=\"[^\"]*?or=([^=\"]*?)\"\\s+method=\"post\">")
    static let patternArchive = Regex2("<a href=\"[^\"]*\" onclick=\"return do_hathdl\\('([0-9]+|org)'\\)\">([^<]+)</a>")
    static let patternArchiverDownloadUrl = Regex2("href=\"([^\"]*)\">Click Here To Start Downloading")
    /// `EhEngine.PATTERN_NEED_HATH_CLIENT`
    static let patternNeedHathClient = Regex2("(You must have a H@H client assigned to your account to use this feature\\.)")
    /// `EhEngine.downloadArchiver` 中的跳转脚本
    static let patternDocumentLocation = Regex2("document.location = \"([^\"]*)\"")

    /// H@H 下载选项与 or 参数。对应 `parse(String)`
    public static func parse(_ body: String) -> Result {
        var result = Result()
        if let m = patternForm.firstMatch(in: body), let or = m[1] {
            result.paramOr = or
        }
        for m in patternArchive.allMatches(in: body) {
            result.archiveList.append(ArchiveItem(res: ParserUtils.trim(m[1]), name: ParserUtils.trim(m[2])))
        }
        return result
    }

    /// 对应 Android ArchiveParser.parseArchiver。按 dltype 区分选项，避免公告和余额移位后读错费用。
    public static func parseArchiver(_ body: String, site: EhSite) -> ArchiverData {
        var data = ArchiverData()
        guard let document = try? SwiftSoup.parse(body),
              let container = (try? document.getElementById("db")) ?? document.body()?.miscChild(0)
        else { return data }
        do {
            for paragraph in try document.select("#db > p, #sidebar p, #sidebar li, #nb p, .funds") {
                let text = try paragraph.text()
                if text.range(of: #"(?i)\b[0-9][0-9,.\s]*\s*(GP|Credits?)\b"#, options: .regularExpression) != nil,
                   text.range(of: #"(?i)\b(cost|spend|price)\b"#, options: .regularExpression) == nil {
                    data.funds = text
                    break
                }
            }
            let typed = try container.select("form input[name=dltype]").size() > 0
            let columns = container.miscChild(site == .e ? 3 : 1)
            for form in try container.select("form") {
                guard let column = form.parent() else { continue }
                let type: String
                if typed {
                    guard let input = try form.select("input[name=dltype]").first() else { continue }
                    type = try input.attr("value")
                } else {
                    // 旧页面没有 dltype，仅在列中确有表单时采用原站点布局。
                    guard form === column.miscChild(1) else { continue }
                    if column === columns?.miscChild(0) { type = "org" }
                    else if column === columns?.miscChild(1) { type = "res" }
                    else { continue }
                }
                let cost = try column.select("div > strong").first()?.text()
                let size = try column.select("p strong").first()?.text()
                let url = try form.attr("action")
                if type == "org" {
                    data.originalCost = cost
                    data.originalSize = size
                    data.originalUrl = url
                } else if type == "res" {
                    data.resampleCost = cost
                    data.resampleSize = size
                    data.resampleUrl = url
                }
            }
        } catch { return data }
        return data
    }

    /// 归档准备完成页中的下载路径（相对路径）。对应 `parseArchiverDownloadUrl(String)`
    public static func parseArchiverDownloadUrl(_ body: String) -> String? {
        patternArchiverDownloadUrl.firstMatch(in: body)?[1].map { ParserUtils.trim($0) }
    }

    /// POST 归档表单（dltype/dlcheck）后的响应中提取跳转地址。对应 `EhEngine.downloadArchiver` 内联逻辑；
    /// 返回 nil 时 Java 直接返回 null（无下载地址）
    public static func parseArchiverContinueUrl(_ body: String) -> String? {
        patternDocumentLocation.firstMatch(in: body)?[1].map { ParserUtils.trim($0) }
    }

    /// 对应 `EhEngine.downloadArchiver` 末尾的 `"https://" + host + downloadPath`。
    /// - Parameters:
    ///   - host: 跳转页最终响应 URL 的 host（含非默认端口时为 host:port）
    ///   - body: 跳转页响应
    public static func archiverDownloadUrl(host: String, body: String) -> String? {
        // Java 中 downloadPath 为 null 时会拼出 ".../null"，这里返回 nil
        guard let path = parseArchiverDownloadUrl(body), !path.isEmpty else { return nil }
        if path.hasPrefix("https://") || path.hasPrefix("http://") { return path }
        return "https://" + host + path
    }

    /// H@H 下载请求的响应检查。对应 `EhEngine.downloadArchive` 末尾的 PATTERN_NEED_HATH_CLIENT 检查
    public static func checkDownloadArchive(_ body: String) throws {
        if patternNeedHathClient.matches(body) {
            throw EhError.noHAtH
        }
    }
}
