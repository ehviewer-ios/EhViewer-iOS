import Foundation

/// 通知观察封装。观察者释放时自动移除，令牌只由本对象持有。
/// `synchronous` 为 true 时在发送线程同步触发（UIKit 生命周期通知均在主线程发出，可避免异步排队晚于 onOpenURL）。
final class NotificationObservation {
    private let token: NSObjectProtocol

    init(_ name: Notification.Name, object: AnyObject?, synchronous: Bool = false,
         handler: @escaping @Sendable (Notification) -> Void) {
        token = NotificationCenter.default.addObserver(
            forName: name,
            object: object,
            queue: synchronous ? nil : .main,
            using: handler
        )
    }

    deinit { NotificationCenter.default.removeObserver(token) }
}
