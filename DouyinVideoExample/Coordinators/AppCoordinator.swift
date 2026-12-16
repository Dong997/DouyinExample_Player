import UIKit

/// 应用级协调器
/// 职责：管理导航控制器，启动 HomeCoordinator
///
/// 同时作为**组合根**：播放器相关对象（缓存 / 预加载 / 对象池 / 播放服务 / 编排 / 视图模型）
/// 在这里一次性装配并把配置与依赖向下注入，业务层不再通过 `Xxx.shared` 取实例。
@MainActor
class AppCoordinator: Coordinator {

    var childCoordinators: [Coordinator] = []

    private let navigationController: UINavigationController
    private let configuration: PlayerKitConfiguration
    private let orientationGate: PlayerOrientationGate

    init(
        navigationController: UINavigationController,
        configuration: PlayerKitConfiguration = .default,
        orientationGate: PlayerOrientationGate
    ) {
        self.navigationController = navigationController
        self.configuration = configuration
        self.orientationGate = orientationGate
    }

    func start() {
        // 1) 缓存与本地代理
        let videoCache = VideoCacheManager(configuration: configuration)
        // 2) 字节级预加载（与播放链路共用同一个缓存实例）
        let preloadManager = VideoPreloadManager(cache: videoCache, configuration: configuration)
        // 3) 播放器对象池与播放服务
        let playerPool = DYPlayerPool(
            maxPoolSize: configuration.playback.poolSize,
            preparationTimeout: configuration.playback.preparationTimeout
        )
        let playbackService = DYPlaybackService(pool: playerPool, cache: videoCache)
        let playback = DYPlayerManager(pool: playerPool, playback: playbackService)
        // 4) 播放编排（重试次数 / 退避基数与倍数来自配置）
        let resumeTimeStore = ResumeTimeStore()
        let playbackCoordinator = PlayerCoordinator(
            playback: playback,
            cache: videoCache,
            configuration: configuration,
            resumeTimeStore: resumeTimeStore,
            networkMonitor: .shared
        )
        // 5) 首页视图模型与导航
        let viewModel = HomeViewModel(
            coordinator: playbackCoordinator,
            preloadManager: preloadManager,
            resumeTimeStore: resumeTimeStore
        )
        let homeCoordinator = HomeCoordinator(
            navigationController: navigationController,
            viewModel: viewModel,
            playback: playback,
            videoCache: videoCache,
            configuration: configuration,
            orientationGate: orientationGate
        )
        childCoordinators.append(homeCoordinator)
        homeCoordinator.parentCoordinator = self
        homeCoordinator.start()
    }
}
