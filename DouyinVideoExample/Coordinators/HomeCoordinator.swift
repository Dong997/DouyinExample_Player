import UIKit

/// 首页协调器
/// 职责：
/// 1. 创建并配置 HomeViewController + HomeViewModel
/// 2. 处理首页到详情页的导航（push）
/// 3. 处理首页到全屏播放的导航（present）
@MainActor
class HomeCoordinator: Coordinator {

    var childCoordinators: [Coordinator] = []
    weak var parentCoordinator: Coordinator?

    private let navigationController: UINavigationController
    private let viewModel: HomeViewModel
    private let playback: DYPlaybackCoordinating
    private let videoCache: VideoCaching
    private let configuration: PlayerKitConfiguration
    /// 方向闸门：全屏页打开横屏、其余页面锁竖屏
    private let orientationGate: PlayerOrientationGate

    private var fullscreenTransitioningDelegate: FullscreenVideoTransitioningDelegate?

    /// 依赖全部由 `AppCoordinator`（组合根）注入，不再回退到单例
    init(
        navigationController: UINavigationController,
        viewModel: HomeViewModel,
        playback: DYPlaybackCoordinating,
        videoCache: VideoCaching,
        configuration: PlayerKitConfiguration = .default,
        orientationGate: PlayerOrientationGate
    ) {
        self.navigationController = navigationController
        self.viewModel = viewModel
        self.playback = playback
        self.videoCache = videoCache
        self.configuration = configuration
        self.orientationGate = orientationGate
    }

    func start() {
        let homeVC = HomeViewController(
            viewModel: viewModel,
            videoCache: videoCache,
            configuration: configuration
        )
        homeVC.coordinator = self
        navigationController.viewControllers = [homeVC]
    }

    /// 导航到详情页
    /// - Parameters:
    ///   - videoURL: 视频地址
    ///   - seekTime: 跳转时间
    ///   - player: 播放器会话
    func showDetail(videoURL: URL, seekTime: TimeInterval, player: DYVideoPlayerSession) {
        let detailCoordinator = DetailCoordinator(
            navigationController: navigationController,
            videoURL: videoURL,
            seekTime: seekTime,
            player: player,
            playback: playback
        )
        detailCoordinator.parentCoordinator = self
        detailCoordinator.onPlayRecommended = { [weak self] in
            self?.handlePlayRecommended()
        }
        childCoordinators.append(detailCoordinator)
        detailCoordinator.start()
    }

    /// 处理推荐视频播放：通知 HomeViewController 加载更多数据并播放
    private func handlePlayRecommended() {
        guard let homeVC = navigationController.viewControllers.first as? HomeViewController else { return }
        homeVC.playRecommendedVideo()
    }

    /// 呈现全屏播放
    ///
    /// 全屏方向语义：进入后跟随设备（竖着拿 = 竖屏全屏，横过来 = 横向全屏），
    /// 由 `PlayerOrientationGate` 保证只有全屏期间允许横屏，列表页始终锁竖屏。
    /// - Parameters:
    ///   - videoURL: 视频地址
    ///   - currentTime: 当前播放时间
    ///   - aspectRatio: 视频宽高比
    ///   - orientationMask: **进入瞬间**的界面方向，仅用于转场动画的旋转方向（不参与方向声明）
    ///   - player: 播放器会话
    ///   - originView: 转场动画原始视图
    ///   - onDismiss: 退出全屏回调（全屏动画结束后触发）
    func presentFullscreen(
        videoURL: URL,
        currentTime: TimeInterval,
        aspectRatio: Double?,
        orientationMask: UIInterfaceOrientationMask,
        player: DYVideoPlayerSession,
        originView: UIView,
        onDismiss: @escaping () -> Void
    ) {
        // 互斥守卫（借鉴参考项目的 isTransitioningFullscreen）：已有全屏页在展示时直接返回，
        // 避免连点全屏按钮造成重复 present、把方向闸门与转场代理覆盖掉
        guard navigationController.presentedViewController == nil else { return }
        let fullscreenVC = FullscreenVideoViewController(
            videoURL: videoURL,
            currentTime: currentTime,
            aspectRatio: aspectRatio,
            player: player,
            playback: playback,
            uiConfiguration: configuration.ui,
            orientationGate: orientationGate
        )
        fullscreenVC.onDismiss = { [weak self] in
            self?.fullscreenTransitioningDelegate = nil
            onDismiss()
        }

        // 强制横屏：配置打开且视频为横版时，全屏只允许横向。
        // 若此时窗口还是竖屏，进全屏会伴随一次转屏，快照飞行会因几何变化而错位，
        // 因此改用淡入淡出（prefersSimpleTransition）。
        let forcesLandscape = configuration.ui.shouldForceLandscape(aspectRatio: aspectRatio)
        let isLandscapeWindow = orientationMask == .landscapeLeft || orientationMask == .landscapeRight
        let transitionDelegate = FullscreenVideoTransitioningDelegate(
            originView: originView,
            fullscreenOrientationMask: forcesLandscape ? .landscape : orientationMask,
            prefersSimpleTransition: forcesLandscape && !isLandscapeWindow
        )
        fullscreenTransitioningDelegate = transitionDelegate
        fullscreenVC.transitioningDelegate = transitionDelegate
        fullscreenVC.modalPresentationStyle = .fullScreen

        // 时序：必须在 present **之前**放开闸门，且掩码与全屏页将要声明的完全一致。
        // UIKit 在 present 的瞬间就会求「App 级方向（AppDelegate → 闸门）∩ 全屏页 supportedInterfaceOrientations」，
        // 交集为空会直接抛异常：
        // "Supported orientations has no common orientation with the application, and
        //  [FullscreenVideoViewController shouldAutorotate] is returning YES"。
        // 之前闸门只在全屏页的 viewWillAppear 里打开（present 之后），强制横屏下就是空交集 → 崩溃。
        orientationGate.enterFullscreen(
            orientationMask: forcesLandscape ? .landscape : .allButUpsideDown
        )

        navigationController.present(fullscreenVC, animated: true, completion: nil)
    }
}
