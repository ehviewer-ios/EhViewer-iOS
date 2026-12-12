import SwiftUI

/// 轻提示。显示在顶层覆盖窗口（见 OverlayWindow.swift），因此在 sheet / 阅读器中也可见。
/// 仅提示卡片本身接收触摸（支持向上滑动快速清除），屏幕其余区域不拦截触摸。
/// 使用原则：只用于“结果在界面上看不到”的操作（复制、错误、后台完成等）；
/// 界面本身已有状态变化（按钮/角标）时不要再弹提示，改用触感反馈。
@MainActor @Observable
final class ToastCenter {
    struct Toast: Identifiable, Equatable {
        let id = UUID()
        var message: String
        var systemImage: String?
        var isError: Bool
    }

    private(set) var current: Toast?
    private var dismissTask: Task<Void, Never>?
    private var currentDuration: Duration = .seconds(2)

    func show(_ message: String, systemImage: String? = nil, duration: Duration = .seconds(2)) {
        present(Toast(message: message, systemImage: systemImage, isError: false), duration: duration)
    }

    /// 以错误样式展示自定义错误文案（红色图标 + 错误触感 + 较长停留时间）
    func showError(_ message: String, duration: Duration = .seconds(3)) {
        present(Toast(message: message, systemImage: "exclamationmark.circle", isError: true), duration: duration)
    }

    func error(_ error: Error) {
        showError(error.localizedDescription)
    }

    func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        current = nil
    }

    /// 仅当指定提示仍处于展示状态时清除，避免旧提示手势误清刚到达的新提示
    func dismiss(id: UUID) {
        guard current?.id == id else { return }
        dismiss()
    }

    /// 拖拽轻提示期间暂停自动消失
    func pauseAutoDismiss(for id: UUID) {
        guard current?.id == id else { return }
        dismissTask?.cancel()
        dismissTask = nil
    }

    /// 拖拽未达到清除阈值或被系统取消时恢复自动消失
    func resumeAutoDismiss(for id: UUID) {
        guard current?.id == id else { return }
        scheduleDismiss(for: id, after: currentDuration)
    }

    private func present(_ toast: Toast, duration: Duration) {
        guard !toast.message.isEmpty else { return }
        current = toast
        currentDuration = duration
        AccessibilityNotification.Announcement(toast.message).post()
        if toast.isError { Haptics.error() }
        scheduleDismiss(for: toast.id, after: duration)
    }

    private func scheduleDismiss(for id: UUID, after duration: Duration) {
        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, self?.current?.id == id else { return }
            self?.current = nil
            self?.dismissTask = nil
        }
    }
}

/// 覆盖窗口中的提示视图
struct ToastView: View {
    let center: ToastCenter
    var onToastFrameChange: (UUID, CGRect) -> Void = { _, _ in }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack {
            if let toast = center.current {
                ToastBanner(
                    toast: toast,
                    center: center,
                    reduceMotion: reduceMotion,
                    onFrameChange: onToastFrameChange
                )
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                .id(toast.id)
                .accessibilityHidden(true) // 已通过 Announcement 播报
            }
            Spacer(minLength: 0)
        }
        .ignoresSafeArea(.keyboard)
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.3), value: center.current)
    }
}

/// 单个轻提示卡片：支持向上滑动快速清除，向下拖动带轻微阻尼回弹
private struct ToastBanner: View {
    let toast: ToastCenter.Toast
    let center: ToastCenter
    let reduceMotion: Bool
    let onFrameChange: (UUID, CGRect) -> Void

    @GestureState private var isDragging = false
    @State private var dragOffset: CGFloat = 0
    @State private var dismissedBySwipe = false

    private var isCurrent: Bool {
        center.current?.id == toast.id
    }

    private var dragOpacity: Double {
        guard dragOffset < 0 else { return 1 }
        return max(0.35, 1 + Double(dragOffset) / 120)
    }

    var body: some View {
        HStack(spacing: 8) {
            if let s = toast.systemImage {
                Image(systemName: s).foregroundStyle(toast.isError ? .red : .primary)
            }
            Text(toast.message).font(.subheadline).lineLimit(3)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
        .padding(.top, 8)
        .contentShape(Rectangle())
        .gesture(dismissDragGesture)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
            onFrameChange(toast.id, frame)
        }
        .offset(y: dragOffset)
        .opacity(dragOpacity)
        .allowsHitTesting(isCurrent && !dismissedBySwipe)
        .padding(.horizontal, 24)
        .onChange(of: isDragging) { _, dragging in
            if dragging {
                center.pauseAutoDismiss(for: toast.id)
            } else if !dismissedBySwipe {
                resetOffsetAnimated()
                center.resumeAutoDismiss(for: toast.id)
            }
        }
    }

    private var dismissDragGesture: some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .global)
            .updating($isDragging) { _, state, _ in
                state = true
            }
            .onChanged { value in
                guard !dismissedBySwipe else { return }
                dragOffset = Self.rubberBandedOffset(for: value.translation.height)
            }
            .onEnded { value in
                guard !dismissedBySwipe else { return }
                if Self.shouldDismiss(
                    translationY: value.translation.height,
                    predictedEndTranslationY: value.predictedEndTranslation.height
                ) {
                    dismissedBySwipe = true
                    center.dismiss(id: toast.id)
                } else {
                    resetOffsetAnimated()
                    center.resumeAutoDismiss(for: toast.id)
                }
            }
    }

    private func resetOffsetAnimated() {
        guard dragOffset != 0 else { return }
        withAnimation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.3, bounce: 0.2)) {
            dragOffset = 0
        }
    }

    /// 向上 1:1 跟随手指，向下轻微阻尼
    static func rubberBandedOffset(for translationY: CGFloat) -> CGFloat {
        guard translationY > 0 else { return translationY }
        return translationY / (1 + translationY / 16)
    }

    /// 上滑达到位移阈值，或带向上速度的快速轻扫时清除
    static func shouldDismiss(translationY: CGFloat, predictedEndTranslationY: CGFloat) -> Bool {
        guard predictedEndTranslationY <= 0 else { return false }
        return translationY <= -20 || predictedEndTranslationY <= -48
    }
}

extension View {
    /// 兼容旧调用：提示已统一显示在覆盖窗口中，此修饰符不再做任何事
    func toastOverlay(_ center: ToastCenter) -> some View { self }
}

/// 触感反馈（UIKit 场景或非视图代码中使用；SwiftUI 视图优先用 `.sensoryFeedback`）
@MainActor
enum Haptics {
    static func success() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
    static func error() { UINotificationFeedbackGenerator().notificationOccurred(.error) }
    static func warning() { UINotificationFeedbackGenerator().notificationOccurred(.warning) }
    static func selection() { UISelectionFeedbackGenerator().selectionChanged() }
    static func light() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
}
