import SwiftUI
import UIKit

/// 顶层覆盖窗口：应用锁、后台隐私遮罩与轻提示都放在这里。
/// 它位于所有 sheet / fullScreenCover 之上（windowLevel = alert + 1），因此：
/// - 阅读器等全屏页面也会被锁屏与隐私遮罩覆盖（多任务切换器快照不泄露内容）；
/// - 在 sheet 中触发的轻提示也能看到。
/// 触摸透传规则：锁屏/遮罩激活时拦截整屏触摸；仅展示轻提示时只拦截提示卡片区域（支持上滑快速清除），
/// 屏幕其余区域与无提示时均直接透传到下层主窗口。
@MainActor
final class OverlayWindowController {
    private static var windows: [ObjectIdentifier: OverlayWindow] = [:]
    private static var disconnectObservers: [ObjectIdentifier: NSObjectProtocol] = [:]

    /// 隐私遮罩可见性：
    /// - 锁屏已不透明覆盖全屏时不再叠加第二层遮罩，避免解锁淡出叠透明度变慢；
    /// - 后台（`.background`）始终遮罩，确保多任务快照不泄露；
    /// - 非活跃（`.inactive`）默认遮罩；仅在认证刚成功解锁、系统正收起 Face ID 弹窗尚未派发 `didActivate` 时暂不遮罩。
    static func shouldShowPrivacyShield(
        shieldEnabled: Bool,
        isLocked: Bool,
        phase: SceneActivity.Phase,
        suppressInactiveShield: Bool
    ) -> Bool {
        guard shieldEnabled, !isLocked else { return false }
        switch phase {
        case .active:
            return false
        case .background:
            return true
        case .inactive:
            return !suppressInactiveShield
        }
    }

    static func install(in scene: UIWindowScene, model: AppModel) {
        let key = ObjectIdentifier(scene)
        guard windows[key] == nil else { return }
        let window = OverlayWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.backgroundColor = .clear
        window.isUserInteractionEnabled = false
        let activity = SceneActivity(scene: scene)
        let root = OverlayRoot(model: model, lock: model.lock, toast: model.toast, activity: activity) { [weak window] interaction in
            window?.apply(interaction)
        }
        let host = UIHostingController(rootView: root)
        host.view.backgroundColor = .clear
        window.rootViewController = host
        window.isHidden = false
        windows[key] = window
        disconnectObservers[key] = NotificationCenter.default.addObserver(
            forName: UIScene.didDisconnectNotification, object: scene, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                windows.removeValue(forKey: key)?.isHidden = true
                if let obs = disconnectObservers.removeValue(forKey: key) {
                    NotificationCenter.default.removeObserver(obs)
                }
            }
        }
    }
}

private struct OverlayInteraction: Equatable {
    var blocksAllTouches: Bool
    var passthroughHitRect: CGRect
}

private final class OverlayWindow: UIWindow {
    private var blocksAllTouches = false
    private var passthroughHitRect: CGRect = .zero

    func apply(_ interaction: OverlayInteraction) {
        blocksAllTouches = interaction.blocksAllTouches
        passthroughHitRect = interaction.passthroughHitRect
        isUserInteractionEnabled = interaction.blocksAllTouches || !interaction.passthroughHitRect.isEmpty
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if blocksAllTouches {
            return super.hitTest(point, with: event)
        }
        guard !passthroughHitRect.isEmpty, passthroughHitRect.contains(point) else {
            return nil
        }
        return super.hitTest(point, with: event)
    }
}

/// 在主窗口视图层级中取得 UIWindowScene 并安装覆盖窗口
struct OverlayWindowInstaller: UIViewRepresentable {
    let model: AppModel

    func makeUIView(context: Context) -> InstallerView {
        let v = InstallerView()
        v.model = model
        return v
    }

    func updateUIView(_ uiView: InstallerView, context: Context) {}

    final class InstallerView: UIView {
        var model: AppModel?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let scene = window?.windowScene, let model else { return }
            OverlayWindowController.install(in: scene, model: model)
        }
    }
}

/// 场景活跃状态（覆盖窗口不在 SwiftUI App 场景树中，scenePhase 环境值不可靠，改用通知）
@MainActor @Observable
final class SceneActivity {
    enum Phase { case active, inactive, background }
    private(set) var phase: Phase
    @ObservationIgnored private var observers: [NotificationObservation] = []

    init(scene: UIScene) {
        phase = scene.activationState == .foregroundActive ? .active
            : (scene.activationState == .background ? .background : .inactive)
        func on(_ name: Notification.Name, _ handler: @escaping @MainActor @Sendable (SceneActivity) -> Void) {
            observers.append(NotificationObservation(name, object: scene, synchronous: true) { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated { if let self { handler(self) } }
                } else {
                    Task { @MainActor [weak self] in if let self { handler(self) } }
                }
            })
        }
        on(UIScene.didActivateNotification) { $0.phase = .active }
        on(UIScene.willDeactivateNotification) { $0.phase = .inactive }
        on(UIScene.didEnterBackgroundNotification) { $0.phase = .background }
        on(UIScene.willEnterForegroundNotification) { $0.phase = .inactive }
    }
}

private struct ToastHitFrame: Equatable {
    var id: UUID
    var rect: CGRect
}

private struct OverlayRoot: View {
    let model: AppModel
    let lock: AppLockModel
    let toast: ToastCenter
    let activity: SceneActivity
    let updateInteraction: (OverlayInteraction) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var returningFromBackground = false
    @State private var toastHitFrame: ToastHitFrame?

    private var lockEnabled: Bool { model.setting(\.enableFingerprint) }
    private var shieldEnabled: Bool { model.setting(\.enabledSecurity) || lockEnabled }
    private var shieldVisible: Bool {
        OverlayWindowController.shouldShowPrivacyShield(
            shieldEnabled: shieldEnabled,
            isLocked: lock.isLocked,
            phase: activity.phase,
            suppressInactiveShield: lock.suppressInactiveShield
        )
    }
    private var blocksAllTouches: Bool { lock.isLocked || shieldVisible }

    private var activeToastRect: CGRect {
        guard !blocksAllTouches,
              let currentID = toast.current?.id,
              let frame = toastHitFrame,
              frame.id == currentID else {
            return .zero
        }
        return frame.rect
    }

    private var interaction: OverlayInteraction {
        OverlayInteraction(blocksAllTouches: blocksAllTouches, passthroughHitRect: activeToastRect)
    }

    var body: some View {
        ZStack {
            if shieldVisible {
                PrivacyShieldView()
            }
            if lock.isLocked {
                LockScreenView(lock: lock).transition(.opacity)
            }
            // 未解锁时不展示 Toast，避免在锁屏顶部泄露后台下载画廊标题
            if !lock.isLocked {
                ToastView(center: toast) { id, rect in
                    guard toast.current?.id == id else { return }
                    let next = ToastHitFrame(id: id, rect: rect)
                    if toastHitFrame != next {
                        toastHitFrame = next
                    }
                }
            }
        }
        .preferredColorScheme(model.preferredColorScheme)
        // 锁屏出现始终即时（0ms），仅解锁淡出使用短过渡，直接露出软件界面
        .animation(reduceMotion || lock.isLocked ? nil : .easeOut(duration: 0.12), value: lock.isLocked)
        .onChange(of: interaction, initial: true) { _, v in updateInteraction(v) }
        .onChange(of: toast.current?.id) { _, id in
            if id == nil { toastHitFrame = nil }
        }
        .onAppear { lock.isEnabled = lockEnabled }
        .onChange(of: lockEnabled) { _, v in lock.isEnabled = v }
        .onChange(of: lock.isLocked) { _, locked in
            if locked {
                // 仅在真正锁屏时收起键盘，避免拉通知/控制中心等短暂 inactive 遮罩打断输入
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            } else if let pending = model.pendingOpenURL {
                model.pendingOpenURL = nil
                model.handleOpenURL(pending)
            }
        }
        .onChange(of: activity.phase) { _, phase in
            switch phase {
            case .background:
                lock.lock()
                lock.clearInactiveShieldSuppression()
                returningFromBackground = true
            case .active:
                lock.clearInactiveShieldSuppression()
                // 只在从后台回来时认证（认证弹窗本身会让场景在 inactive/active 间切换，避免循环弹出）
                if returningFromBackground {
                    returningFromBackground = false
                    if lock.isLocked { Task { await lock.authenticate() } }
                }
            case .inactive:
                break
            }
        }
        .task(id: lock.suppressInactiveShield) {
            // 若解锁完成时场景已是 active（如密码/触控 ID），立刻清除抑制；
            // 若仍处于 Face ID 收起期的 inactive，则等待系统派发 didActivate 或进入后台时清除，避免定时误触闪现遮罩。
            if lock.suppressInactiveShield, activity.phase != .inactive {
                lock.clearInactiveShieldSuppression()
            }
        }
        .task {
            if lock.isLocked { await lock.authenticate() }
        }
    }
}
