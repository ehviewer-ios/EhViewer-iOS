import Foundation
import UIKit
import LocalAuthentication
import EhStorage

/// 应用锁状态（Face ID / Touch ID / 设备密码）。对应 Android `SecurityScene` + `SetSecurityActivity`
/// （Android 的图案锁不移植，统一用系统认证）。
///
/// 是否启用由 `EhSettings.enableFingerprint` 决定（由顶层覆盖窗口 `OverlayRoot` 同步到 `isEnabled`）。
/// 进入后台时调用 `lock()`；若设置了“自动锁定”宽限时间，则记录进入后台的时间，回到前台时超过宽限才锁定。
@MainActor @Observable
final class AppLockModel {
    /// 是否启用应用锁。关闭时自动视为已解锁
    var isEnabled: Bool {
        didSet {
            if !isEnabled {
                isUnlocked = true
                suppressInactiveShield = false
            }
        }
    }
    /// 是否已解锁
    private(set) var isUnlocked: Bool
    /// Face ID 等系统认证刚成功解锁时，系统收起认证弹窗前场景仍短暂处于 `.inactive`；
    /// 此期间暂不显示后台隐私遮罩，避免解锁后还要多等系统派发 `didActivate`。
    private(set) var suppressInactiveShield = false
    private(set) var isAuthenticating = false
    /// 最近一次认证失败的原因
    private(set) var lastError: String?
    /// 当前可用的生物识别方式（回前台或认证前动态刷新，权限被拒/未录入时回落为设备密码）
    private(set) var biometry: Biometry = AppLockModel.queryBiometry()

    /// 进入后台的时间（仅在有宽限时间且当前已解锁时记录）
    @ObservationIgnored private var backgroundDate: Date?
    @ObservationIgnored private var backgroundUptime: TimeInterval?
    /// 锁屏代数：每次锁定递增，防止后台前的在途认证结果覆盖新一轮锁屏
    @ObservationIgnored private var lockGeneration: UInt64 = 0
    @ObservationIgnored private var lifecycleObservers: [NotificationObservation] = []

    /// “自动锁定”宽限时间（秒）的 UserDefaults key。0 为立即锁定
    static let graceSecondsKey = "app_lock_grace_seconds"
    /// 可选的宽限时间：立即 / 1 分钟 / 5 分钟 / 15 分钟
    static let graceOptions = [0, 60, 300, 900]

    static func graceTitle(_ seconds: Int) -> String {
        seconds <= 0 ? "立即" : "\(seconds / 60) 分钟"
    }

    /// 当前宽限时间（秒）
    var graceSeconds: Int { max(0, UserDefaults.standard.integer(forKey: Self.graceSecondsKey)) }

    init(isEnabled: Bool) {
        self.isEnabled = isEnabled
        isUnlocked = !isEnabled
        // 同步监听前后台切换：避免异步 queue: .main 排队晚于冷恢复的 onOpenURL 或多任务快照
        lifecycleObservers = [
            NotificationObservation(UIApplication.willEnterForegroundNotification, object: nil, synchronous: true) { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.refreshBiometry()
                        self?.enforceGracePeriodIfNeeded()
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.refreshBiometry()
                        self?.enforceGracePeriodIfNeeded()
                    }
                }
            },
            NotificationObservation(UIApplication.didEnterBackgroundNotification, object: nil, synchronous: true) { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated { self?.lock() }
                } else {
                    Task { @MainActor [weak self] in self?.lock() }
                }
            },
        ]
    }

    func refreshBiometry() {
        biometry = Self.queryBiometry()
    }

    convenience init(settings: EhSettings) {
        self.init(isEnabled: settings.enableFingerprint)
    }

    /// 需要显示锁屏
    var isLocked: Bool { isEnabled && !isUnlocked }

    /// 进入后台时调用。宽限时间为 0 时立即锁定，否则记录进入后台的时间
    func lock() {
        guard isEnabled else { return }
        lockGeneration &+= 1
        suppressInactiveShield = false
        let grace = graceSeconds
        if grace <= 0 || !isUnlocked {
            isUnlocked = false
            backgroundDate = nil
            backgroundUptime = nil
        } else if backgroundDate == nil {
            backgroundDate = Date()
            backgroundUptime = ProcessInfo.processInfo.systemUptime
        }
    }

    /// 场景回到 `.active`、进入后台或兜底超时后，恢复非活跃状态下的隐私遮罩
    func clearInactiveShieldSuppression() {
        suppressInactiveShield = false
    }

    /// 回到前台或处理外部入口前同步核对宽限期，超时即刻锁定（墙上时钟被调回时也锁定）
    func enforceGracePeriodIfNeeded() {
        guard let date = backgroundDate else { return }
        let uptime = backgroundUptime
        backgroundDate = nil
        backgroundUptime = nil
        guard isEnabled else { return }
        let grace = TimeInterval(graceSeconds)
        let elapsed = Date().timeIntervalSince(date)
        let elapsedUptime = uptime.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0
        if elapsed < 0 || elapsed >= grace || elapsedUptime >= grace {
            lockGeneration &+= 1
            suppressInactiveShield = false
            isUnlocked = false
        }
    }

    /// 发起认证。成功后解锁；若期间再次进入后台并锁定，则丢弃过期的认证结果
    @discardableResult
    func authenticate(reason: String = "解锁 EhViewer") async -> Bool {
        await authenticate(reason: reason, evaluator: Self.evaluate)
    }

    @discardableResult
    func authenticate(reason: String = "解锁 EhViewer",
                      evaluator: (String) async -> EvaluateResult) async -> Bool {
        guard !isAuthenticating else { return false }
        isAuthenticating = true
        let generation = lockGeneration
        defer { isAuthenticating = false }
        let ok = await evaluator(reason)
        guard generation == lockGeneration else { return false }
        switch ok {
        case .success:
            isUnlocked = true
            suppressInactiveShield = true
            lastError = nil
            return true
        case .unavailable:
            // 设备未设置密码：无法锁定，直接放行（与系统行为一致）
            isUnlocked = true
            suppressInactiveShield = true
            lastError = nil
            return true
        case let .failure(message):
            refreshBiometry()
            lastError = message
            return false
        }
    }

    enum EvaluateResult: Equatable {
        case success
        case unavailable
        case failure(String?)
    }

    /// 执行一次 `.deviceOwnerAuthentication`（生物识别，失败可回落设备密码）
    static func evaluate(reason: String) async -> EvaluateResult {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            return .unavailable
        }
        do {
            let ok = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            return ok ? .success : .failure(nil)
        } catch let e as LAError {
            switch e.code {
            case .userCancel, .systemCancel, .appCancel:
                return .failure(nil)
            case .passcodeNotSet:
                return .unavailable
            case .biometryLockout:
                return .failure("生物识别已锁定，请使用设备密码解锁。")
            case .authenticationFailed:
                return .failure("验证未通过，请重试。")
            default:
                return .failure(e.localizedDescription)
            }
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    /// 设备是否可用系统认证（未设置密码时为 false）
    static var canAuthenticate: Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
    }

    struct Biometry: Equatable {
        let name: String
        let systemImage: String
        /// true 表示生物识别硬件可用且已授权；false 表示仅使用设备密码
        let isBiometric: Bool
        /// 生物识别因未授权/未录入等原因不可用（仍可用设备密码）
        let biometryUnavailableReason: String?
    }

    /// 动态查询当前生物识别状态（标准中文名称，权限关闭或未录入时回落为“设备密码”）
    static func queryBiometry() -> Biometry {
        let context = LAContext()
        var error: NSError?
        let available = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
        let hardwareName: String
        let symbol: String
        switch context.biometryType {
        case .faceID:
            hardwareName = "面容 ID"
            symbol = "faceid"
        case .touchID:
            hardwareName = "触控 ID"
            symbol = "touchid"
        case .opticID:
            hardwareName = "视控 ID"
            symbol = "opticid"
        default:
            return Biometry(name: "设备密码", systemImage: "lock", isBiometric: false, biometryUnavailableReason: nil)
        }
        if available {
            return Biometry(name: hardwareName, systemImage: symbol, isBiometric: true, biometryUnavailableReason: nil)
        }
        let reason: String?
        if let la = error as? LAError {
            switch la.code {
            case .biometryNotEnrolled:
                reason = "未设置\(hardwareName)，将使用设备密码验证。"
            case .biometryNotAvailable:
                reason = "未开启\(hardwareName)权限或暂不可用，将使用设备密码验证。"
            case .biometryLockout:
                reason = "\(hardwareName)已锁定，将使用设备密码验证。"
            default:
                reason = nil
            }
        } else {
            reason = nil
        }
        return Biometry(name: "设备密码", systemImage: "lock", isBiometric: false, biometryUnavailableReason: reason)
    }

    static var biometry: Biometry { queryBiometry() }
}
