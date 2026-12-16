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

    private var fullscreenOverlay: FullscreenOverlayController?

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
        // 状态栏 / Home Indicator 由列表页按闸门状态声明，这里把同一个闸门实例交给它
        homeVC.orientationGate = orientationGate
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
        // 全屏已改为独立 window 浮层（见 FullscreenOverlayController）：
        // 不再 present 页面、也不再有转场代理。方向闸门的放开、播放器视图的真实迁移、
        // 进出动画都由浮层内部按固定时序完成（先开闸门 → 再建窗 → 再迁视图）。
        let overlay: FullscreenOverlayController
        if let existing = fullscreenOverlay {
            overlay = existing
        } else {
            let created = FullscreenOverlayController(
                configuration: configuration,
                playback: playback,
                orientationGate: orientationGate
            )
            fullscreenOverlay = created
            overlay = created
        }
        AppLog.ui.info("Fullscreen entry requested: url=\(videoURL.lastPathComponent, privacy: .public), origin=\(originView.bounds.dyLogString, privacy: .public), inWindow=\(originView.window != nil, privacy: .public)")
        // 重复进入由浮层自己守卫（已有一层浮层时直接返回，并打日志）
        overlay.present(
            videoURL: videoURL,
            currentTime: currentTime,
            aspectRatio: aspectRatio,
            player: player,
            originView: originView,
            onDismiss: onDismiss
        )
    }
}
