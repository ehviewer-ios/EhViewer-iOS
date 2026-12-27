import Foundation
import EhNetwork

/// 对应 SpiderQueen.SpiderWorker 的一次请求。只在实际收到更多字节时延长等待时间。
struct PageTransfer: Sendable {
    struct Stalled: Error {}

    private struct Activity {
        var lastData = ContinuousClock.now
        var received: Int64 = 0
    }

    private let activity = LockedBox(Activity())
    private let start = ContinuousClock.now
    let timeout: Duration?

    init(timeout: Duration?) {
        self.timeout = timeout
    }

    private func markStarted() {
        activity.withLock {
            if $0.received == 0 {
                $0.lastData = .now
            }
        }
    }

    func received(_ count: Int64) {
        activity.withLock {
            guard count > $0.received else { return }
            $0.received = count
            $0.lastData = .now
        }
    }

    var summary: String {
        let (seconds, attoseconds) = start.duration(to: .now).components
        return "\(seconds * 1000 + attoseconds / 1_000_000_000_000_000) ms，\(activity.get.received) B"
    }

    /// 请求完成即撤销计时器。若长时间无数据，等待传输层完成取消后再由调用方清理临时文件。
    func run<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        guard let timeout else { return try await operation() }
        return try await withThrowingTaskGroup(of: T.self) { group in
            defer { group.cancelAll() }
            group.addTask {
                markStarted()
                return try await operation()
            }
            group.addTask {
                while true {
                    let deadline = activity.get.lastData + timeout
                    if deadline <= .now { throw Stalled() }
                    try await Task.sleep(until: deadline, clock: .continuous)
                }
            }
            guard let value = try await group.next() else { throw CancellationError() }
            return value
        }
    }

    /// 系统传输层的超时和无数据计时器可能同时到期，以先到达的结果为准。
    static func isTimeout(_ error: Error) -> Bool {
        if error is Stalled { return true }
        if let e = error as? URLError { return e.code == .timedOut }
        if let e = error as? EhTransportError { return e == .timedOut }
        if case let EhError.network(reason) = error {
            return reason == EhTransportError.timedOut.description || reason == URLError(.timedOut).localizedDescription
        }
        return false
    }

    /// 只记录错误类别。网络和解析错误的原始描述可能含 URL、主机、响应内容或凭据。
    static func reason(_ error: Error) -> String {
        if error is Stalled { return "无数据超时" }
        if isTimeout(error) { return "连接超时" }
        if error is CancellationError { return "取消" }
        if let e = error as? URLError { return "连接错误 \(e.code.rawValue)" }
        if let e = error as? EhTransportError {
            switch e {
            case .connectionFailed: return "连接失败"
            case .tlsFailed: return "TLS 失败"
            case .unresolvedHost: return "解析主机失败"
            default: return "传输错误"
            }
        }
        guard let e = error as? EhError else { return "请求失败" }
        switch e {
        case .http(let code): return "HTTP \(code)"
        case .network: return "网络错误"
        case .parse: return "解析失败"
        case .cloudflareChallenge: return "站点验证"
        case .other, .server, .banned: return "站点错误"
        default: return e.localizedDescription
        }
    }
}
