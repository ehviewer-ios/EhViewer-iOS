import EhStorage
import Foundation

/// 将下载队列的页数和字节进度折算为一次系统后台任务的进度。对应 Android DownloadService 的进度通知。
public struct DownloadTaskProgress: Sendable {
    /// 同一个 Progress 的总量保持不变，最后一个单位留给任务收尾。
    public static let totalUnits: Int64 = 1_000_000_000
    public private(set) var fraction = 0.0
    public var completedUnits: Int64 {
        min(Int64((fraction * Double(Self.totalUnits)).rounded()), Self.totalUnits - 1)
    }

    public init() {}

    /// 每次按当前队列重新计算。追加画廊、修正页数或重试时，旧百分比不再适用。
    public mutating func update(processed: Int64, total: Int64) {
        fraction = total > 0 ? Double(min(max(processed, 0), total)) / Double(total) : 0
    }

    /// 后台续传只显示当前项和剩余数量，不包含标题、地址或旧任务的错误。
    public static func recoveryDescription(current: DownloadInfo?, waiting: Int, hasArchives: Bool) -> String? {
        var parts: [String] = []
        if let current, current.state == DownloadInfo.stateDownload {
            parts.append(current.total > 0 ? "当前 \(current.finished)/\(current.total) 页" : "正在准备下载")
        }
        if waiting > 0 { parts.append("\(waiting) 个画廊等待中") }
        if hasArchives { parts.append("正在处理归档") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
