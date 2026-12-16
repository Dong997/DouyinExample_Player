//
//  转场机制（容器脱离约束 → frame 动画 → 装回约束、先转屏再动画、容器铺满 window）参考自
//  AlloyPlayer (https://github.com/sunimp/AlloyPlayer)，MIT License, Copyright (c) 2026 Sun。
//
import UIKit

/// 全屏浮层控制器：把播放器容器挂在**当前 scene 的 key window** 上（与参考项目一致），
/// 不新建 UIWindow，转屏由宿主 window 走系统标准转场动画。
///
/// 为什么不再用独立 window：
/// 二级 window 上的 `requestGeometryUpdate` 没有系统转场动画，画面是"硬翻"；
/// 参考项目的容器就挂在宿主 window 上，转屏是标准动画。退出也改为与参考项目一致：
/// 先回正、再收缩（容器在回正期间保持铺满，跟着系统转场动画一起转）。
///
/// 层级（与参考项目一致）：window → 根视图 → 全屏容器（最高层）→ 内容页 view。
/// 状态栏 / Home Indicator 由内容页以**子控制器**身份声明，宿主页负责转发。
@MainActor
final class FullscreenOverlayController {

    /// 播放器模块配置（组合根注入，不新增单例）
    private let configuration: PlayerKitConfiguration
    /// 播放编排（与列表共用同一实现）
    private let playback: DYPlaybackCoordinating
    /// 方向闸门（与 AppDelegate 共用同一实例）
    private let orientationGate: PlayerOrientationGate

    /// 全屏容器（挂在宿主 window 的最高层）。
    /// 必须是强引用：容器在被 `addSubview` 到 window 之前没有其它持有者，
    /// 用 weak 会在赋值后立刻被释放，导致进入流程静默中断（点全屏没有任何反应）。
    private var containerView: UIView?
    /// 浮层内容页
    private var content: FullscreenVideoViewController?
    /// 宿主 window（转屏请求发在它的 scene 上）
    private weak var hostWindow: UIWindow?
    /// 原始小窗视图（弱引用：cell 被回收时自动失效，退化为淡出）
    private weak var originView: UIView?
    /// 退出完成后的回调（通知列表恢复状态、把画面迁回 cell）
    private var onDismiss: (() -> Void)?
    /// 退出动画进行中，防重入
    private var isDismissing = false
    /// 设备方向观察者（对齐参考项目：全屏中设备转回竖屏 → 自动退出）
    private var deviceOrientationObserver: NSObjectProtocol?
    /// 上一次设备方向，用于识别"转到竖屏"这次跃迁，避免重复触发
    private var lastDeviceOrientation: UIDeviceOrientation = .unknown

    init(
        configuration: PlayerKitConfiguration,
        playback: DYPlaybackCoordinating,
        orientationGate: PlayerOrientationGate
    ) {
        self.configuration = configuration
        self.playback = playback
        self.orientationGate = orientationGate
    }

    /// 是否正在全屏
    var isPresenting: Bool {
        containerView != nil
    }

    // MARK: - 进入

    /// 进入全屏浮层。
    ///
    /// 时序（对齐参考项目）：开闸门 → 把容器加到宿主 window 最高层、内容页作为子控制器迁入
    /// （`playVideo()` → `playWithCache(in:)` → `updateContainer`，真实播放器视图迁移，AVPlayerLayer 不中断）
    /// → 容器脱离约束摆到原小窗位置 → （强制横屏时先转屏）→ frame 展开 → 装回约束。
    func present(
        videoURL: URL,
        currentTime: TimeInterval,
        aspectRatio: Double?,
        player: DYVideoPlayerSession,
        originView: UIView,
        onDismiss: @escaping () -> Void
    ) {
        guard containerView == nil, !isDismissing else {
            AppLog.ui.error("Fullscreen overlay present skipped: alreadyPresented=\(self.containerView != nil, privacy: .public), isDismissing=\(self.isDismissing, privacy: .public), originWindowNil=\(originView.window == nil, privacy: .public)")
            return
        }
        // 宿主：originView 所在的 key window（多 Scene 安全，不读 UIApplication.keyWindow）
        guard let window = containerHostWindow(for: originView),
              window.rootViewController != nil else {
            AppLog.ui.error("Fullscreen overlay skipped: no key window for origin view")
            return
        }
        let contentVC = FullscreenVideoViewController(
            videoURL: videoURL,
            currentTime: currentTime,
            aspectRatio: aspectRatio,
            player: player,
            playback: playback,
            uiConfiguration: configuration.ui,
            orientationGate: orientationGate
        )
        contentVC.onRequestClose = { [weak self] in
            self?.dismiss(animated: true)
        }
        // 横屏退出：阶段一（收缩）由浮层执行，阶段二（交接）由全屏页触发
        contentVC.onBeginExitShrink = { [weak self] completion in
            self?.beginExitShrink(completion: completion)
        }
        contentVC.onFinishExit = { [weak self] in
            self?.finishExitAfterAlign()
        }
        // 进场展开前：容器与内容页 view 同步到 window.bounds（不依赖 autoresizing）
        contentVC.onSyncHostGeometry = { [weak self, weak contentVC] in
            guard let self, let window = self.hostWindow, let container = self.containerView else { return }
            UIView.performWithoutAnimation {
                container.frame = window.bounds
                contentVC?.view.frame = container.bounds
                container.layoutIfNeeded()
                contentVC?.view.layoutIfNeeded()
            }
        }

        let container = UIView(frame: window.bounds)
        container.backgroundColor = .black
        container.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.frame = window.bounds

        self.content = contentVC
        self.hostWindow = window
        self.originView = originView
        self.onDismiss = onDismiss

        // 强制加载并完成播放器视图迁移（真实视图，播放不中断）
        contentVC.loadViewIfNeeded()
        contentVC.view.frame = container.bounds
        contentVC.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(contentVC.view)

        // 与参考项目一致：容器直接加到宿主 window 上（不是子控制器），置顶
        window.addSubview(container)
        window.bringSubviewToFront(container)
        self.containerView = container
        AppLog.ui.info("Fullscreen overlay attached: container=\(container.frame.dyLogString, privacy: .public), content=\(contentVC.view.frame.dyLogString, privacy: .public), window=\(window.bounds.dyLogString, privacy: .public), hidden=\(container.isHidden, privacy: .public), alpha=\(container.alpha, privacy: .public)")

        // 内容页不再是子控制器，进入初始化（开闸门 / 方向刷新 / 控件）由这里驱动；
        // 内部会先做一次归属校验，保证播放器视图确实挂进全屏容器
        contentVC.didAttachToWindow()
        // 状态栏与 Home Indicator 由根控制器按闸门状态重新查询
        window.rootViewController?.setNeedsStatusBarAppearanceUpdate()
        window.rootViewController?.setNeedsUpdateOfHomeIndicatorAutoHidden()

        // 全屏期间观察设备方向：转回竖屏自动退出（列表页不观察，保证锁竖屏）
        startObservingDeviceOrientation()

        // 与参考项目一致：先摆到原小窗位置（frame 模式），再展开
        contentVC.logPlayerAttachment(stage: "beforeEntry")
        var startRect = screenRect(of: originView, in: contentVC.view)
        // 起点无效（cell 已不在 window / 尺寸为零）时不要用零矩形起跳，
        // 否则播放器视图会被摆成 0x0，看起来就是"全屏里没有画面"。
        if startRect.width < 1 || startRect.height < 1 {
            AppLog.ui.error("Fullscreen entry source rect invalid: originInWindow=\(originView.window != nil, privacy: .public), rect=\(startRect.dyLogString, privacy: .public), fallbackToFullBounds")
            startRect = contentVC.view.bounds
        }
        contentVC.prepareEntry(from: startRect)
        // 跟随设备：直接展开；强制横屏：先转屏，等真实回调到了再展开
        contentVC.requestEntryLandscape()
    }

    // MARK: - 退出

    /// 退出全屏浮层（竖屏路径：无旋转阶段，直接收缩或淡出）
    func dismiss(animated: Bool) {
        guard containerView != nil, let content, !isDismissing else { return }
        isDismissing = true
        guard animated else {
            closeOverlay()
            return
        }
        if let rect = exitTargetRect(in: content), content.hasAttachedPlayerView {
            content.runExit(to: rect) { [weak self] in
                self?.closeOverlay()
            }
        } else {
            content.runFadeExit { [weak self] in
                self?.closeOverlay()
            }
        }
    }

    /// 横屏退出的阶段一：仍在横屏时把画面等比缩到目标卡片（背景与控制层一起淡出）。
    /// 目标矩形用屏幕坐标中转换算，横屏坐标系里宽高自然互换，转回竖屏后与卡片一致。
    private func beginExitShrink(completion: @escaping () -> Void) {
        guard let content, !isDismissing else {
            completion()
            return
        }
        // 收缩前把三层几何一次性对齐到 window.bounds（不依赖 autoresizing）：
        // 容器 → 内容页 view → 播放器容器，然后再算目标卡片矩形。
        if let window = hostWindow, let container = containerView {
            UIView.performWithoutAnimation {
                container.frame = window.bounds
                content.view.frame = container.bounds
                container.layoutIfNeeded()
                content.view.layoutIfNeeded()
            }
            AppLog.ui.info("Fullscreen exit geometry synced: window=\(window.bounds.dyLogString, privacy: .public), container=\(container.frame.dyLogString, privacy: .public), content=\(content.view.frame.dyLogString, privacy: .public)")
        }
        content.syncGeometryToWindow()
        isDismissing = true
        guard let rect = exitTargetRect(in: content), content.hasAttachedPlayerView else {
            content.runFadeExit { [weak self] in
                self?.closeOverlay()
            }
            return
        }
        content.runExit(to: rect) { completion() }
    }

    /// 横屏退出的阶段二：收缩完成后交接出去，再让宿主 window 走系统转场回正。
    private func finishExitAfterAlign() {
        guard let content else {
            closeOverlay()
            return
        }
        if let rect = exitTargetRect(in: content) {
            content.alignCard(to: rect)
        }
        closeOverlay()
    }

    /// 退出几何动画的前置条件：来源视图仍在 window、目标矩形有效、播放器视图确实在容器里
    private func exitTargetRect(in content: FullscreenVideoViewController) -> CGRect? {
        guard let originView, originView.window != nil, !originView.bounds.isEmpty else { return nil }
        let rect = screenRect(of: originView, in: content.view)
        guard rect.width > 1, rect.height > 1, rect.intersects(content.view.bounds) else { return nil }
        return rect
    }

    /// 迁移播放器视图回原 cell、移除容器、复位闸门与状态栏宿主：所有退出路径的统一收尾
    private func closeOverlay() {
        guard let container = containerView else {
            isDismissing = false
            return
        }
        // 关键顺序：先把画面迁回原 cell 并恢复约束，再移除容器，中间不存在"两边都没有画面"的帧
        //
        // 注意：这里**不能**调用 `syncGeometryToWindow()`。
        // 它会把容器 frame 设回 `view.bounds`（全屏尺寸），等于在"收缩到卡片"之后
        // 又恢复成满屏，中间多渲染一帧设备高度 —— 正是真机截图里的那一帧。
        // 收缩结束时的卡片 frame 必须原样接到迁移，中间不做任何几何重置。
        content?.logExitGeometry(stage: "before-migrate")
        content?.restorePlaybackAfterExit()
        let callback = onDismiss
        onDismiss = nil
        callback?()
        // 迁移后立刻布局，让播放器视图的 edges 约束马上落到卡片尺寸
        if let originView {
            originView.layoutIfNeeded()
            content?.logExitGeometry(stage: "after-migrate")
            content?.logPostExitGeometry(cellContainer: originView)
        }

        content?.view.removeFromSuperview()
        container.removeFromSuperview()
        // 状态栏 / Home Indicator 交回列表页（按闸门状态重新查询）
        hostWindow?.rootViewController?.setNeedsStatusBarAppearanceUpdate()
        hostWindow?.rootViewController?.setNeedsUpdateOfHomeIndicatorAutoHidden()

        content = nil
        containerView = nil
        originView = nil
        isDismissing = false
        stopObservingDeviceOrientation()
        // 兜底：任何路径退出都要收闸门（正常路径已在全屏页里收过，这里幂等）
        // 回正已在收缩之前完成（先回正、再收缩，与参考项目一致），这里不再请求方向
        orientationGate.exitFullscreen()
    }

    // MARK: - 设备方向

    /// 与参考项目 `DeviceOrientationFullscreenController` 同规则：
    /// 全屏期间设备转回竖屏 → 自动退出。
    /// 只在浮层存在时观察（列表页锁竖屏，绝不响应方向变化去转窗口）。
    private func startObservingDeviceOrientation() {
        guard deviceOrientationObserver == nil else { return }
        lastDeviceOrientation = UIDevice.current.orientation
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        deviceOrientationObserver = NotificationCenter.default.addObserver(
            forName: UIDevice.orientationDidChangeNotification,
            object: UIDevice.current,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleDeviceOrientationChange() }
        }
    }

    private func stopObservingDeviceOrientation() {
        guard let observer = deviceOrientationObserver else { return }
        NotificationCenter.default.removeObserver(observer)
        deviceOrientationObserver = nil
        UIDevice.current.endGeneratingDeviceOrientationNotifications()
    }

    private func handleDeviceOrientationChange() {
        let orientation = UIDevice.current.orientation
        defer { lastDeviceOrientation = orientation }
        guard orientation.isPortrait, !lastDeviceOrientation.isPortrait else { return }
        guard content != nil, !isDismissing else { return }
        // 交由全屏页走它自己的"先回正、再收缩"退出序列
        content?.requestExitFromSystem()
    }

    // MARK: - 宿主与坐标

    /// 取 originView 所在 scene 的 key window（不新建 window，也不读废弃的 UIApplication.keyWindow）
    private func containerHostWindow(for originView: UIView) -> UIWindow? {
        if let window = originView.window, window.isKeyWindow {
            return window
        }
        guard let scene = originView.window?.windowScene else { return nil }
        if let key = scene.windows.first(where: { $0.isKeyWindow }) {
            return key
        }
        // 兜底：scene 里层级最高的普通 window（不含 alert 等系统层）
        let fallback = scene.windows.filter { $0.windowLevel == .normal }.first ?? scene.windows.first
        AppLog.ui.warning("Fullscreen host window fallback: originInKeyWindow=false, picked=\(fallback != nil, privacy: .public), sceneWindows=\(scene.windows.count, privacy: .public)")
        return fallback
    }

    /// 把 `view` 的 bounds 换算到 `target` 的坐标系（同 window 内直接转换，跨层用屏幕坐标中转）
    private func screenRect(of view: UIView, in target: UIView) -> CGRect {
        let screenRect = view.convert(view.bounds, to: nil)
        return target.convert(screenRect, from: nil)
    }
}

extension UIViewController {
    /// 沿着 presented / navigation / tabBar 找到当前真正可见的控制器
    var dy_topVisibleViewController: UIViewController {
        if let presented = presentedViewController {
            return presented.dy_topVisibleViewController
        }
        if let nav = self as? UINavigationController, let top = nav.topViewController {
            return top.dy_topVisibleViewController
        }
        if let tab = self as? UITabBarController, let selected = tab.selectedViewController {
            return selected.dy_topVisibleViewController
        }
        return self
    }
}
