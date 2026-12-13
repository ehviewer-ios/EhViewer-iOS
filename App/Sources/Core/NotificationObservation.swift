import Foundation

/// 注册到主队列的通知。观察者释放时自动移除，令牌只由本对象持有。
final class NotificationObservation {
    private let token: NSObjectProtocol

    init(_ name: Notification.Name, object: AnyObject?, handler: @escaping @Sendable (Notification) -> Void) {
        token = NotificationCenter.default.addObserver(forName: name, object: object, queue: .main, using: handler)
    }

    deinit { NotificationCenter.default.removeObserver(token) }
}
