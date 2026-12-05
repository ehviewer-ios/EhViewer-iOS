import UIKit
import AVFoundation
import MediaPlayer

/// 音量键翻页。对应 Android `onKeyDown(KEYCODE_VOLUME_UP/DOWN)`。
///
/// iOS 没有音量键事件：激活音频会话后 KVO `outputVolume`，检测到变化即视为按键，
/// 再通过隐藏的 `MPVolumeView` 滑块把音量复位（同时隐藏系统音量 HUD）。
/// 默认关闭（`EhSettings.volumePage` 默认 false），副作用在阅读设置中说明。
@MainActor
final class ReaderVolumeKeyObserver: NSObject {
    var onVolumeUp: (() -> Void)?
    var onVolumeDown: (() -> Void)?

    private let volumeView = MPVolumeView(frame: CGRect(x: -200, y: -200, width: 100, height: 40))
    private var observation: NSKeyValueObservation?
    private var interruptionObserver: NSObjectProtocol?
    private var originalVolume: Float = 0.5
    private var baseline: Float = 0.5
    private var attached = false
    /// 抑制复位滑块期间自身的 KVO 回调（避免非 1/16 步进的蓝牙设备无限翻页）
    private var suppressingUntil: ContinuousClock.Instant = .now
    /// 递增序号，防止旧 detach 的延迟 setActive(false) 停用新附着的音频会话
    private static var sessionGeneration: UInt64 = 0

    deinit {
        observation?.invalidate()
        if let obs = interruptionObserver { NotificationCenter.default.removeObserver(obs) }
    }

    func attach(to view: UIView) {
        guard !attached else { return }
        attached = true
        Self.sessionGeneration &+= 1
        volumeView.alpha = 0.01
        volumeView.isUserInteractionEnabled = false
        view.addSubview(volumeView)

        activateSession()
        let session = AVAudioSession.sharedInstance()
        originalVolume = session.outputVolume
        // 尽量不改动用户音量：只有音量在两端（继续按键不会产生变化）时才挪开一格
        baseline = min(max(originalVolume, Self.step), 1 - Self.step)
        if abs(baseline - originalVolume) > 0.01 { setSystemVolume(baseline) }

        observation = session.observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            guard let value = change.newValue else { return }
            Task { @MainActor in self?.volumeChanged(value) }
        }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: session, queue: .main
        ) { [weak self] notification in
            guard let typeVal = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: typeVal) == .ended else { return }
            MainActor.assumeIsolated { self?.activateSession() }
        }
    }

    private func activateSession() {
        let session = AVAudioSession.sharedInstance()
        // ambient + mixWithOthers：不打断其他 App 的音频
        try? session.setCategory(.ambient, options: [.mixWithOthers])
        try? session.setActive(true)
    }

    /// 系统音量一格（16 级）
    private static let step: Float = 1.0 / 16

    func detach() {
        guard attached else { return }
        attached = false
        observation?.invalidate()
        observation = nil
        if let obs = interruptionObserver {
            NotificationCenter.default.removeObserver(obs)
            interruptionObserver = nil
        }
        if abs(AVAudioSession.sharedInstance().outputVolume - originalVolume) > 0.01 {
            setSystemVolume(originalVolume)
        }
        let view = volumeView
        let gen = Self.sessionGeneration
        // 稍后移除，让复位音量生效；若期间已重新 attach（gen 变化）则不停用音频会话
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            view.removeFromSuperview()
            if Self.sessionGeneration == gen {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
    }

    private func volumeChanged(_ value: Float) {
        guard attached else { return }
        if ContinuousClock.now < suppressingUntil {
            // 非精确 1/16 步进设备复位后的实际音量作为新基线，避免无限触发
            baseline = min(max(value, Self.step), 1 - Self.step)
            return
        }
        // 自己复位产生的回调
        if abs(value - baseline) < 0.015 { return }
        if value > baseline {
            onVolumeUp?()
        } else {
            onVolumeDown?()
        }
        setSystemVolume(baseline)
    }

    private func setSystemVolume(_ value: Float) {
        guard let slider = volumeView.subviews.compactMap({ $0 as? UISlider }).first else { return }
        suppressingUntil = ContinuousClock.now + .milliseconds(250)
        // MPVolumeView 的滑块需要异步设置才会生效
        DispatchQueue.main.async {
            slider.value = value
        }
    }
}
