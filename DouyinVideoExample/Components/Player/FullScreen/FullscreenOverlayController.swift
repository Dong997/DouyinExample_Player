//
//  转场机制（容器脱离约束 → frame 动画 → 装回约束、先转屏再动画、容器铺满 window）参考自
//  AlloyPlayer (https://github.com/sunimp/AlloyPlayer)，MIT License, Copyright (c) 2026 Sun。
//
import UIKit

/// 全屏浮层控制器：用独立 `UIWindow` 承载真实播放器视图，替代原先的 present 独立页。
///
/// 选型说明：独立 window（`windowLevel = .normal + 1`）而不是把容器挂到 key window 上：
/// - 独立 window 天然盖住导航栈与所有 present 层，不需要和导航栏 / tab bar / alert 抢 z-order；
/// - 收起时整窗隐藏即可，key window 的视图树里零残留，不会出现"容器忘了摘"；
/// - `rootViewController` 让全屏页继续以 VC 身份参与方向与状态栏决策，
///   `PlayerOrientationGate`（App 级）∩ 页面 `supportedInterfaceOrientations` 的交集规则原样保留；
///   挂 key window 只能靠子视图 + 伪 VC，方向声明会退化成 App 级一把抓；
/// - 多 Scene：window 用 `sourceView.window?.windowScene` 构造，不读 `UIApplication.keyWindow`。
///
/// 转场：进出都是**真实视图形变**（`playerContainerView` 的 transform），零快照。
/// `AVPlayerLayer` 的画面由独立合成层提供，`snapshotView` 拍不到，用快照必然出黑块。
@MainActor
final class FullscreenOverlayController {

    /// 播放器模块配置（组合根注入，不新增单例）
    private let configuration: PlayerKitConfiguration
    /// 播放编排（与列表共用同一实现）
    private let playback: DYPlaybackCoordinating
    /// 方向闸门（与 AppDelegate 共用同一实例）
    private let orientationGate: PlayerOrientationGate

    /// 浮层窗口：存在即代表处于全屏（重复进入的守卫）
    private var overlayWindow: UIWindow?
    /// 浮层内容页
    private var content: FullscreenVideoViewController?
    /// 原始小窗视图（弱引用：cell 被回收时自动失效，转场退回淡出）
    private weak var originView: UIView?
    /// 退出完成后的回调（通知列表恢复状态、把画面迁回 cell）
    private var onDismiss: (() -> Void)?
    /// 退出动画进行中，防重入
    private var isDismissing = false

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
        overlayWindow != nil
    }

    // MARK: - 进入

    /// 进入全屏浮层。
    ///
    /// 时序：开闸门 → 建窗 → 强制加载内容页（`playVideo()` 把真实播放器视图迁进容器）→
    /// 起点形变 → 显示窗口 → 动画到全屏。
    /// - Parameters:
    ///   - videoURL: 视频地址
    ///   - currentTime: 进入时的播放进度
    ///   - aspectRatio: 宽高比（决定是否强制横屏）
    ///   - player: 播放器会话
    ///   - originView: 原始小窗视图（转场起点，同时也是退出时的落点）
    ///   - onDismiss: 退出完成回调
    func present(
        videoURL: URL,
        currentTime: TimeInterval,
        aspectRatio: Double?,
        player: DYVideoPlayerSession,
        originView: UIView,
        onDismiss: @escaping () -> Void
    ) {
        // 重复进入守卫：已有一层浮层时直接返回（等价于参考项目的 isTransitioningFullscreen）
        guard overlayWindow == nil, !isDismissing else { return }
        // 多 Scene：从来源视图所在的 scene 建窗，拿不到就放弃进入（不能瞎猜 key window）
        guard let scene = originView.window?.windowScene else {
            AppLog.ui.error("Fullscreen overlay skipped: origin view has no windowScene")
            return
        }

        let forcesLandscape = configuration.ui.shouldForceLandscape(aspectRatio: aspectRatio)
        let mask: UIInterfaceOrientationMask = forcesLandscape ? .landscape : .allButUpsideDown

        // 闸门必须先放开，且与内容页将要声明的范围同源（App 级 ∩ 页面声明不能为空）
        orientationGate.enterFullscreen(orientationMask: mask)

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

        let window = UIWindow(windowScene: scene)
        window.windowLevel = .normal + 1
        window.backgroundColor = .black
        window.rootViewController = contentVC

        self.originView = originView
        self.content = contentVC
        self.onDismiss = onDismiss
        self.overlayWindow = window

        // 强制加载视图：viewDidLoad → playVideo() → playWithCache(in:) → updateContainer，
        // 播放器视图以**真实视图**迁入容器，AVPlayerLayer 不重建、播放不中断。
        contentVC.loadViewIfNeeded()
        contentVC.view.frame = window.bounds
        contentVC.view.layoutIfNeeded()

        // 对齐 AlloyPlayer 的进入次序：先把播放器视图摆到原小窗位置（frame 模式），
        // 再显示窗口，再（必要时先转屏）展开。
        // 起点在转屏后需要按新几何重算一次（参考项目 rotate 之后的 updateFullscreenContainerFrame）
        contentVC.entrySourceRectProvider = { [weak self] in
            guard let self, let content = self.content, let origin = self.originView else { return .zero }
            return self.screenRect(of: origin, in: content.view)
        }
        let startRect = screenRect(of: originView, in: contentVC.view)
        contentVC.prepareEntry(from: startRect)
        window.isHidden = false
        // 跟随设备：直接展开；强制横屏：先 requestGeometryUpdate 转屏，
        // 等 viewWillTransition 真实回调到了再展开（旋转与展开并行会导致"旋转后又从小变大"）
        contentVC.requestEntryLandscape()
    }

    // MARK: - 退出

    /// 退出全屏浮层。
    ///
    /// 触发方是全屏页（点击关闭 / 系统中断），这里只负责"形变 → 迁回 → 收窗"这一段。
    /// 方向回正由全屏页在 `beginExit()` 里完成，并且在真正回正之后才调到这里。
    func dismiss(animated: Bool) {
        guard let window = overlayWindow, let content = content, !isDismissing else { return }
        isDismissing = true

        // 退出几何动画的前置条件（参考项目只在来源视图可用时才做 frame 转场；
        // 这里再补两条它没覆盖的：目标矩形必须仍落在屏幕内、播放器视图必须真的在容器里，
        // 否则动画中途只会是一块空黑，正是"从大变小"看起来别扭的原因之一）
        let targetRect: CGRect? = originView.flatMap { origin -> CGRect? in
            guard origin.window != nil, !origin.bounds.isEmpty else { return nil }
            let rect = self.screenRect(of: origin, in: content.view)
            guard rect.width > 1, rect.height > 1, rect.intersects(content.view.bounds) else { return nil }
            return rect
        }

        let finish = { [weak self] in
            guard let self else { return }
            // 关键顺序：先把画面迁回原 cell 并恢复约束，再收窗口。
            // 迁移在同一 runloop 内完成且浮层仍覆盖着落点，中间不存在"两边都没有画面"的帧。
            self.content?.restorePlaybackAfterExit()
            let callback = self.onDismiss
            self.onDismiss = nil
            callback?()
            window.isHidden = true
            window.rootViewController = nil
            self.overlayWindow = nil
            self.content = nil
            self.isDismissing = false
            // 兜底：任何路径退出都要收闸门（正常路径已在全屏页 beginExit 里收过，这里幂等）
            self.orientationGate.exitFullscreen()
        }

        guard animated else {
            finish()
            return
        }
        if let targetRect, content.hasAttachedPlayerView {
            // 来源 cell 仍可见且播放器视图在容器里：做真实视图形变（frame 动画）
            content.runExit(to: targetRect) { finish() }
        } else {
            // 来源不可用 / 没有播放器视图：整页淡出，不做空缩放
            content.runFadeExit { finish() }
        }
    }

    // MARK: - 坐标换算

    /// 把 `view` 的 bounds 换算到 `target` 的坐标系。
    ///
    /// 用屏幕坐标中转：来源与目标可能分属两个 window（列表在主 window，浮层在独立 window），
    /// 直接跨 window `convert(_:to:)` 会得到不可靠结果。
    private func screenRect(of view: UIView, in target: UIView) -> CGRect {
        let screenRect = view.convert(view.bounds, to: nil)
        return target.convert(screenRect, from: nil)
    }
}
