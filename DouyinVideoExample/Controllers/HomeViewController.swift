import UIKit
import SnapKit
import Combine

/// 首页控制器
/// 职责仅限于：
/// 1. UI 布局与构建
/// 2. CollectionView 数据源/代理
/// 3. 将用户交互转发给 ViewModel
/// 4. 订阅 ViewModel 的 Published 属性驱动 UI 更新
/// 5. 通过 Coordinator 处理导航（不直接 push/present）
class HomeViewController: UIViewController, DYOrientationConfigurable {
    /// 全屏浮层的内容页：全屏期间由它声明状态栏与 Home Indicator 偏好
    /// 方向闸门（组合根 → HomeCoordinator 注入）：它的 `isFullscreenActive` 同时是
    /// "是否处于全屏"的判定，状态栏与 Home Indicator 的显隐直接读它
    weak var orientationGate: PlayerOrientationGate?
    /// 设备方向观察者：列表内正在播放时设备转横 → 自动进全屏（对齐参考项目规则）
    private var deviceOrientationObserver: NSObjectProtocol?
    /// 上一次设备方向，用于识别"转到横屏"这次跃迁
    private var lastDeviceOrientation: UIDeviceOrientation = .unknown
    /// 状态栏 / Home Indicator 转发给全屏子控制器；没有子控制器时返回 nil，保持本页默认行为
    /// 全屏激活（浮层存在）时隐藏状态栏、用浅色样式、自动隐藏底部指示条；退出即恢复。
    /// 状态由闸门驱动：全屏页在进入时打开闸门、退出时收闸门，浮层负责触发重查。
    override var prefersStatusBarHidden: Bool { orientationGate?.isFullscreenActive ?? false }

    override var preferredStatusBarStyle: UIStatusBarStyle {
        (orientationGate?.isFullscreenActive ?? false) ? .lightContent : .default
    }

    override var prefersHomeIndicatorAutoHidden: Bool { orientationGate?.isFullscreenActive ?? false }


    #if DEBUG
    /// 调试缓存问题时可临时打开；默认保留磁盘缓存，避免抵消预加载收益。
    private static let shouldClearVideoCacheOnLaunch = false
    #endif

    // MARK: - Dependencies

    private let viewModel: HomeViewModel
    private let videoCache: VideoCaching

    /// 播放器模块配置（UI 组：预览节流等，由组合根注入）
    private let configuration: PlayerKitConfiguration
    private var cancellables = Set<AnyCancellable>()

    /// 标记是否已触发首次视频播放，避免 reloadData 后硬编码延迟
    private var hasPlayedFirstVideo = false

    /// 用户主动暂停标记：为 true 时任何自动播放路径都不得恢复播放，直到用户自己恢复或切换到别的视频
    private var isUserPaused = false

    /// 中心播放触发的重入保护：playVideo 会触发布局，布局回调会再次进入同一个判定方法
    private var isEnsuringCenterPlayback = false

    /// 追加推荐视频后需要滚动到的首条索引；等待 collectionView 增量插入完成后再执行。
    private var pendingRecommendedIndexPath: IndexPath?

    /// 当前正在播放视频的 Cell 弱引用
    /// 避免通过 cellForItem(at:) 查找时因 Cell 未就绪/已回收导致封面图无法隐藏
    private weak var currentPlayingCell: VideoCell?

    /// 导航协调器，由 HomeCoordinator 注入
    weak var coordinator: HomeCoordinator?

    // MARK: - UI Components

    private let bottomBar: UIView = {
        let barView = UIView()
        barView.backgroundColor = UIColor.gray
        return barView
    }()

    private let bottomStack: UIStackView = {
        let stackView = UIStackView()
        stackView.axis = .horizontal
        stackView.alignment = .center
        stackView.distribution = .equalSpacing
        stackView.spacing = 24
        return stackView
    }()

    private lazy var collectionView: UICollectionView = {
        let layout = UICollectionViewFlowLayout()
        layout.itemSize = .zero
        layout.minimumInteritemSpacing = 0
        layout.minimumLineSpacing = 0
        layout.sectionInset = .zero
        layout.scrollDirection = .vertical

        let cv = UICollectionView(frame: .zero, collectionViewLayout: layout)
        cv.backgroundColor = .black
        cv.delegate = self
        cv.dataSource = self
        cv.isPagingEnabled = true
        cv.contentInsetAdjustmentBehavior = .never
        cv.register(VideoCell.self, forCellWithReuseIdentifier: VideoCell.identifier)
        return cv
    }()

    // MARK: - Initialization

    /// 所有依赖由组合根（`HomeCoordinator` → `AppCoordinator`）显式注入，不再回退到单例
    init(
        viewModel: HomeViewModel,
        videoCache: VideoCaching,
        configuration: PlayerKitConfiguration = .default
    ) {
        self.viewModel = viewModel
        self.videoCache = videoCache
        self.configuration = configuration
        super.init(nibName: nil, bundle: nil)
    }

    /// 本控制器只支持代码创建（工程未使用 storyboard 承载首页）
    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("HomeViewController 只支持通过 init(viewModel:videoCache:) 创建")
    }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .gray

        #if DEBUG
        if Self.shouldClearVideoCacheOnLaunch {
            Task { await self.videoCache.clearAllCache() }
        }
        #endif
        Task { _ = await self.videoCache.start() }

        navigationController?.interactivePopGestureRecognizer?.delegate = self
        navigationController?.interactivePopGestureRecognizer?.isEnabled = true

        setupUI()
        bindViewModel()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        restorePlayerIfNeeded()
        // 与真实播放状态对齐：从详情页/全屏返回后暂停标记不能滞后，否则会误拦截后续自动播放
        isUserPaused = viewModel.currentPlayer.state == .paused
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        startObservingDeviceOrientation()
        ensureVisibleCenterVideoPlaying(reason: "viewDidAppear")
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if let layout = collectionView.collectionViewLayout as? UICollectionViewFlowLayout {
            let size = collectionView.bounds.size
            if layout.itemSize != size {
                layout.itemSize = size
                layout.invalidateLayout()
            }
        }
        // 布局完成即视为 cell 已就绪的确定事件，替代原来的定时轮询兜底
        guard collectionView.bounds.width > 0, collectionView.bounds.height > 0 else { return }
        ensureVisibleCenterVideoPlaying(reason: "viewDidLayoutSubviews")
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopObservingDeviceOrientation()
        let player = viewModel.currentPlayer
        if let container = player.containerView, container.isDescendant(of: collectionView) {
            player.pause()
        }
    }

    // MARK: - 设备方向（自动进全屏）

    /// 与参考项目 `DeviceOrientationFullscreenController` 同规则：
    /// 列表内正在播放 + 设备转到横屏 → 自动进全屏。
    ///
    /// 冲突处理：列表页在非全屏状态必须锁竖屏，所以这里**只观察、不转窗口**——
    /// 收到方向变化的唯一动作是"进入全屏"（进入后由全屏页放开方向闸门），
    /// 列表自身永远不会因为设备方向而旋转。这是为保证列表锁竖屏加的唯一约束。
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
        // 只认"转到横屏"这一次跃迁，避免同一方向反复触发
        guard orientation.isLandscape, !lastDeviceOrientation.isLandscape else { return }
        // 列表页锁竖屏的前提下，只有真正满足"列表内、非全屏、正在播放"才自动进全屏
        guard view.window != nil, !(orientationGate?.isFullscreenActive ?? false) else { return }
        guard viewModel.playerState == .playing,
              let indexPath = viewModel.currentPlayingIndexPath else { return }
        presentFullscreen(for: indexPath)
    }

    // MARK: - UI Setup

    private func setupUI() {
        view.addSubview(bottomBar)
        bottomBar.snp.makeConstraints { make in
            make.leading.trailing.equalToSuperview()
            make.bottom.equalTo(view.safeAreaLayoutGuide.snp.bottom)
            make.height.equalTo(60)
        }

        view.addSubview(collectionView)
        collectionView.snp.makeConstraints { make in
            make.leading.trailing.top.equalToSuperview()
            make.bottom.equalTo(bottomBar.snp.top)
        }

        bottomBar.addSubview(bottomStack)
        bottomStack.snp.makeConstraints { make in
            make.leading.trailing.equalToSuperview().inset(16)
            make.top.bottom.equalToSuperview().inset(8)
        }
        let home = makeTabItem(image: UIImage(systemName: "house.fill"), title: "首页", highlighted: true)
        let friends = makeTabItem(image: UIImage(systemName: "person.2.fill"), title: "朋友")
        let plusImage = UIImage(systemName: "plus.circle.fill")?.withConfiguration(UIImage.SymbolConfiguration(pointSize: 28, weight: .bold))
        let plus = makeTabItem(image: plusImage, title: "")
        let messages = makeTabItem(image: UIImage(systemName: "message.fill"), title: "消息")
        let me = makeTabItem(image: UIImage(systemName: "person.crop.circle"), title: "我")
        [home, friends, plus, messages, me].forEach { bottomStack.addArrangedSubview($0) }
    }

    private func makeTabItem(image: UIImage?, title: String, highlighted: Bool = false) -> UIStackView {
        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleAspectFit
        imageView.tintColor = highlighted ? .white : UIColor.white.withAlphaComponent(0.7)
        let label = UILabel()
        label.text = title
        label.font = UIFont.systemFont(ofSize: 12, weight: .medium)
        label.textAlignment = .center
        label.textColor = highlighted ? .white : UIColor.white.withAlphaComponent(0.7)
        let stack = UIStackView(arrangedSubviews: [imageView, label])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 4
        return stack
    }

    // MARK: - Binding

    private func bindViewModel() {
        // 播放器开始播放时直接隐藏封面图（绕过 Combine receive(on:) 延迟）
        viewModel.onPlayerStartPlaying = { [weak self] in
            self?.fadeOutCoverImage()
        }

        viewModel.$videos
            .receive(on: DispatchQueue.main)
            .sink { [weak self] videos in
                guard let self = self else { return }
                let currentCount = self.collectionView.numberOfItems(inSection: 0)
                AppLog.ui.info("Home videos update oldCount=\(currentCount, privacy: .public), newCount=\(videos.count, privacy: .public), windowReady=\(self.view.window != nil, privacy: .public)")
               
                self.applyVideoCollectionUpdate(oldCount: currentCount, newCount: videos.count)
            }
            .store(in: &cancellables)

        viewModel.$playerState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                AppLog.ui.info("Home observed playerState=\(String(describing: state), privacy: .public), currentIndex=\(String(describing: self?.viewModel.currentPlayingIndexPath), privacy: .public)")
                self?.updateCurrentCellControlView { controlView in
                    controlView.updateCenterBtnState(state)
                }
                if state == .playing {
                    self?.hasPlayedFirstVideo = true
                    self?.fadeOutCoverImage()
                }
            }
            .store(in: &cancellables)

        viewModel.$progressInfo
            .receive(on: DispatchQueue.main)
            .sink { [weak self] info in
                self?.updateCurrentCellControlView { controlView in
                    controlView.updateProgress(currentTime: info.currentTime, totalTime: info.totalTime)
                }
            }
            .store(in: &cancellables)

        viewModel.$bufferProgress
            .receive(on: DispatchQueue.main)
            .sink { [weak self] progress in
                self?.updateCurrentCellControlView { controlView in
                    controlView.updateBuffer(progress: progress)
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - Player Control（通过 ViewModel 间接调用 PlayerCoordinator）

    @discardableResult
    private func playVideo(at indexPath: IndexPath) -> Bool {
        guard let cell = collectionView.cellForItem(at: indexPath) as? VideoCell else { return false }
        return playVideo(at: indexPath, with: cell)
    }

    @discardableResult
    private func playVideo(at indexPath: IndexPath, with cell: VideoCell) -> Bool {
        let index = indexPath.item
        guard viewModel.videos.indices.contains(index) else { return false }
        let video = viewModel.videos[index]

        currentPlayingCell = cell
        AppLog.flicker.info("[FlickerTrace] Home playVideo begin index=\(index, privacy: .public), cell=\(String(ObjectIdentifier(cell).hashValue, radix: 16), privacy: .public), url=\(video.videoURL.lastPathComponent, privacy: .public), currentIndex=\(String(describing: self.viewModel.currentPlayingIndexPath), privacy: .public), playerState=\(String(describing: self.viewModel.currentPlayer.state), privacy: .public), cellBounds=\(String(describing: cell.bounds), privacy: .public), containerBounds=\(String(describing: cell.playerContainerView.bounds), privacy: .public)")

        let preboundPlayer = viewModel.bindPreloadedPlayerIfNeeded(at: index, containerView: cell.playerContainerView)
        let canShowVideoImmediately = preboundPlayer?.isPlayingTargetURL == true && preboundPlayer?.isReadyForDisplay == true

        viewModel.playVideo(at: indexPath, containerView: cell.playerContainerView)

        let player = viewModel.currentPlayer
        AppLog.flicker.info("[FlickerTrace] Home playVideo requested index=\(index, privacy: .public), cell=\(String(ObjectIdentifier(cell).hashValue, radix: 16), privacy: .public), playerState=\(String(describing: player.state), privacy: .public), playerURL=\(String(describing: player.currentURL?.absoluteString), privacy: .public), originalURL=\(String(describing: player.originalURL?.absoluteString), privacy: .public), playerContainerMatches=\(player.containerView === cell.playerContainerView, privacy: .public)")
        if player.isPlaying(url: video.videoURL), player.state == .playing || canShowVideoImmediately {
            // 已有可显示的视频画面时不再盖封面，避免预加载命中后的二次闪烁。
            cell.hideCoverImage(animated: !canShowVideoImmediately)
        } else {
            // 播放开始前保持 last-frame/封面稳定，等待 .playing 回调后再淡出。
            cell.showCoverImage()
        }

        cell.controlView.delegate = self
        if player.state == .paused || player.state == .idle {
            cell.controlView.updateCenterBtnState(.preparing)
        } else {
            cell.controlView.updateCenterBtnState(player.state)
        }
        cell.controlView.updateProgress(currentTime: player.currentTime, totalTime: player.duration)

        cell.onTitleTapped = { [weak self] in
            guard let self = self else { return }
            let currentTime = self.viewModel.currentPlayer.currentTime
            self.coordinator?.showDetail(
                videoURL: video.videoURL,
                seekTime: currentTime,
                player: self.viewModel.currentPlayer
            )
        }
        return true
    }

    private func restorePlayerIfNeeded() {
        guard let indexPath = viewModel.currentPlayingIndexPath,
              let cell = collectionView.cellForItem(at: indexPath) as? VideoCell,
              viewModel.videos.indices.contains(indexPath.item) else {
            return
        }
        viewModel.restorePlayer(at: indexPath, containerView: cell.playerContainerView)
    }

    private func applyVideoCollectionUpdate(oldCount: Int, newCount: Int) {
        guard oldCount != newCount else { return }

        if oldCount == 0 || newCount < oldCount {
            hasPlayedFirstVideo = false
            collectionView.reloadData()
            runPendingRecommendedPlaybackIfNeeded()
            collectionView.layoutIfNeeded()
            ensureVisibleCenterVideoPlaying(reason: "videosReload")
            return
        }

        let insertedIndexPaths = (oldCount..<newCount).map { IndexPath(item: $0, section: 0) }
        collectionView.performBatchUpdates {
            collectionView.insertItems(at: insertedIndexPaths)
        } completion: { [weak self] _ in
            guard let self = self else { return }
            self.runPendingRecommendedPlaybackIfNeeded()
            self.ensureVisibleCenterVideoPlaying(reason: "videosInserted")
        }
    }

    /// 由「布局完成 / 可见性变化」等确定事件驱动：把中心可见视频拉起播放。
    ///
    /// 不再使用定时轮询兜底；判定「该不该播」除了 `.playing` 还包含用户手动暂停：
    /// 同一 index 且用户主动暂停时直接返回，避免恢复播放覆盖用户意图。
    @discardableResult
    private func ensureVisibleCenterVideoPlaying(reason: String) -> Bool {
        // 全屏浮层与首页共用同一个 window；旋转触发首页重新布局时，
        // 不要让中心播放逻辑改写当前全屏视频的 index 或播放器。
        guard !(orientationGate?.isFullscreenActive ?? false) else {
            return false
        }
        guard isViewLoaded, view.window != nil, !viewModel.videos.isEmpty else {
            AppLog.ui.info("Home center playback skipped reason=\(reason, privacy: .public), loaded=\(self.isViewLoaded, privacy: .public), windowReady=\(self.view.window != nil, privacy: .public), videos=\(self.viewModel.videos.count, privacy: .public)")
            return false
        }

        view.layoutIfNeeded()
        collectionView.layoutIfNeeded()

        let visibleRect = CGRect(origin: collectionView.contentOffset, size: collectionView.bounds.size)
        let visiblePoint = CGPoint(x: visibleRect.midX, y: visibleRect.midY)
        let indexPath = collectionView.indexPathForItem(at: visiblePoint) ?? centeredVisibleIndexPath()

        guard let indexPath = indexPath else {
            AppLog.ui.warning("Home center playback missing indexPath reason=\(reason, privacy: .public), point=\(String(describing: visiblePoint), privacy: .public), visibleCount=\(self.collectionView.visibleCells.count, privacy: .public)")
            return false
        }

        // 目标视频变了：用户此前的暂停意图只对原来那条视频有效
        if viewModel.currentPlayingIndexPath != indexPath {
            isUserPaused = false
        }

        let player = viewModel.currentPlayer
        AppLog.ui.debug("Home center playback reason=\(reason, privacy: .public), index=\(indexPath.item, privacy: .public), currentIndex=\(String(describing: self.viewModel.currentPlayingIndexPath), privacy: .public), userPaused=\(self.isUserPaused, privacy: .public), playerState=\(String(describing: player.state), privacy: .public)")

        if viewModel.currentPlayingIndexPath == indexPath {
            if isUserPaused {
                AppLog.ui.info("Home center playback skipped by user pause reason=\(reason, privacy: .public), index=\(indexPath.item, privacy: .public)")
                return true
            }
            // 同一条视频已在播放/准备中就不再重复发起，避免 updateContainer 触发布局后自触发重建
            switch player.state {
            case .playing, .preparing, .buffering:
                if player.state == .playing {
                    hasPlayedFirstVideo = true
                }
                return true
            default:
                break
            }
        }

        guard let cell = collectionView.cellForItem(at: indexPath) as? VideoCell else {
            AppLog.ui.warning("Home center playback missing cell reason=\(reason, privacy: .public), index=\(indexPath.item, privacy: .public), visibleCount=\(self.collectionView.visibleCells.count, privacy: .public)")
            return false
        }

        // playVideo 会改动约束并触发一次布局，布局回调又会回到本方法；用重入标记防止自触发重建
        guard !isEnsuringCenterPlayback else { return false }
        isEnsuringCenterPlayback = true
        defer { isEnsuringCenterPlayback = false }

        AppLog.ui.info("Home center playback start reason=\(reason, privacy: .public), index=\(indexPath.item, privacy: .public), userPaused=\(self.isUserPaused, privacy: .public)")
        _ = playVideo(at: indexPath, with: cell)
        return true
    }

    private func presentFullscreen(for indexPath: IndexPath) {
        guard viewModel.videos.indices.contains(indexPath.item) else {
            AppLog.ui.error("Fullscreen entry skipped: index out of range \(indexPath.item, privacy: .public), videos=\(self.viewModel.videos.count, privacy: .public)")
            return
        }
        guard let cell = collectionView.cellForItem(at: indexPath) as? VideoCell else {
            AppLog.ui.error("Fullscreen entry skipped: no visible cell for index \(indexPath.item, privacy: .public), visibleCells=\(self.collectionView.visibleCells.count, privacy: .public)")
            return
        }
        let video = viewModel.videos[indexPath.item]
        let player = viewModel.currentPlayer
        // 仅用于转场动画方向；全屏期间的方向跟随设备，由 PlayerOrientationGate 控制
        let currentOrientation = view.window?.windowScene?.interfaceOrientation
        let presentationMask: UIInterfaceOrientationMask
        if currentOrientation == .landscapeLeft {
            presentationMask = .landscapeLeft
        } else if currentOrientation == .landscapeRight {
            presentationMask = .landscapeRight
        } else {
            presentationMask = .portrait
        }

        cell.controlView.updateFullscreenState(isFullScreen: true)
        coordinator?.presentFullscreen(
            videoURL: video.videoURL,
            currentTime: player.currentTime,
            aspectRatio: video.aspectRatio,
            orientationMask: presentationMask,
            player: player,
            originView: cell.playerContainerView
        ) { [weak self] in
            guard let self else { return }
            if let restoredCell = self.collectionView.cellForItem(at: indexPath) as? VideoCell {
                restoredCell.controlView.delegate = self
                restoredCell.controlView.updateFullscreenState(isFullScreen: false)
            }
            self.restoreAfterFullscreen(at: indexPath)
        }
    }

    /// 把画面从全屏容器迁回原 cell。
    /// 找不到 cell 就按 index 滚动后再找；仍然找不到则暂停，避免出现"只剩声音"。
    private func restoreAfterFullscreen(at indexPath: IndexPath) {
        guard viewModel.videos.indices.contains(indexPath.item) else {
            viewModel.pauseCurrent()
            return
        }
        if let cell = collectionView.cellForItem(at: indexPath) as? VideoCell {
            cell.controlView.delegate = self
            viewModel.restoreAfterFullscreen(at: indexPath, containerView: cell.playerContainerView)
            cell.controlView.updateCenterBtnState(.playing)
        } else {
            collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: false)
            collectionView.layoutIfNeeded()
            if let cell = collectionView.cellForItem(at: indexPath) as? VideoCell {
                cell.controlView.delegate = self
                viewModel.restoreAfterFullscreen(at: indexPath, containerView: cell.playerContainerView)
                cell.controlView.updateCenterBtnState(.playing)
            } else {
                // 兜底：没有任何可承载画面的容器，暂停播放（不能只留声音）
                viewModel.pauseCurrent()
                AppLog.ui.error("Fullscreen restore failed: no cell for index \(indexPath.item, privacy: .public), playback paused")
            }
        }
    }

    // MARK: - UI Helper

    /// 获取当前播放 Cell 的控制视图并执行闭包更新，避免重复的 guard-let-cell 模式
    private func updateCurrentCellControlView(_ update: (DYPlayerControlView) -> Void) {
        guard let indexPath = viewModel.currentPlayingIndexPath,
              let cell = collectionView.cellForItem(at: indexPath) as? VideoCell else { return }
        update(cell.controlView)
    }

    /// 播放器就绪后淡出封面图，实现「封面→视频画面」的无缝过渡
    /// 抖音做法：视频画面渲染后，封面图以 0.3s 动画淡出
    /// 优先使用存储的 currentPlayingCell 弱引用，避免 cellForItem(at:) 找不到 Cell
    private func fadeOutCoverImage() {
        if let cell = currentPlayingCell {
            AppLog.flicker.info("[FlickerTrace] Home fadeOutCoverImage using currentPlayingCell cell=\(String(ObjectIdentifier(cell).hashValue, radix: 16), privacy: .public), currentIndex=\(String(describing: self.viewModel.currentPlayingIndexPath), privacy: .public)")
            cell.hideCoverImage(animated: true)
            return
        }
        // 兜底：弱引用失效时回退到 cellForItem(at:) 查找
        guard let indexPath = viewModel.currentPlayingIndexPath,
              let cell = collectionView.cellForItem(at: indexPath) as? VideoCell else { return }
        AppLog.flicker.info("[FlickerTrace] Home fadeOutCoverImage fallback index=\(indexPath.item, privacy: .public), cell=\(String(ObjectIdentifier(cell).hashValue, radix: 16), privacy: .public)")
        cell.hideCoverImage(animated: true)
    }

    // MARK: - Recommended Video

    /// 加载更多视频数据并播放第一条推荐视频
    /// 由 DetailCoordinator 通过 HomeCoordinator 触发
    func playRecommendedVideo() {
        let moreVideos = VideoModel.moreData()
        let startIndex = viewModel.videos.count
        pendingRecommendedIndexPath = IndexPath(item: startIndex, section: 0)
        viewModel.videos.append(contentsOf: moreVideos)
    }

    private func runPendingRecommendedPlaybackIfNeeded() {
        guard let targetIndexPath = pendingRecommendedIndexPath,
              viewModel.videos.indices.contains(targetIndexPath.item) else { return }
        pendingRecommendedIndexPath = nil
        collectionView.scrollToItem(at: targetIndexPath, at: .centeredVertically, animated: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self = self else { return }
            if self.collectionView.cellForItem(at: targetIndexPath) is VideoCell {
                self.playVideo(at: targetIndexPath)
            }
        }
    }
}

// MARK: - UICollectionViewDelegate & DataSource

extension HomeViewController: UICollectionViewDelegate, UICollectionViewDataSource {

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        return viewModel.videos.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: VideoCell.identifier, for: indexPath) as! VideoCell
        let video = viewModel.videos[indexPath.item]
        cell.configure(with: video)
        // UI 配置从组合根贯穿到控制层（预览 seek 节流）
        cell.controlView.previewSeekThrottleInterval = configuration.ui.previewSeekThrottle
        AppLog.flicker.info("[FlickerTrace] Home cellForItem index=\(indexPath.item, privacy: .public), cell=\(String(ObjectIdentifier(cell).hashValue, radix: 16), privacy: .public)")
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        guard let videoCell = cell as? VideoCell else { return }
        let index = indexPath.item
        AppLog.flicker.info("[FlickerTrace] Home willDisplay index=\(index, privacy: .public), cell=\(String(ObjectIdentifier(videoCell).hashValue, radix: 16), privacy: .public), currentIndex=\(String(describing: self.viewModel.currentPlayingIndexPath), privacy: .public), playerState=\(String(describing: self.viewModel.currentPlayer.state), privacy: .public), contentOffset=\(String(describing: collectionView.contentOffset), privacy: .public)")
        if let prebound = viewModel.bindPreloadedPlayerIfNeeded(at: index, containerView: videoCell.playerContainerView) {
            AppLog.flicker.info("[FlickerTrace] Home willDisplay bound preloaded index=\(index, privacy: .public), cell=\(String(ObjectIdentifier(videoCell).hashValue, radix: 16), privacy: .public), playerState=\(String(describing: prebound.session.state), privacy: .public), readyForDisplay=\(prebound.isReadyForDisplay, privacy: .public), preloadedReady=\(prebound.isPreloadedAndReady, privacy: .public), containerMatches=\(prebound.session.containerView === videoCell.playerContainerView, privacy: .public)")
            if prebound.isPlayingTargetURL, prebound.isReadyForDisplay {
                videoCell.hideCoverImage(animated: false)
            }
            if prebound.session.state == .paused || prebound.session.state == .idle {
                videoCell.controlView.updateCenterBtnState(.preparing)
            }
        }

        if viewModel.currentPlayingIndexPath == indexPath, !isUserPaused, viewModel.currentPlayer.state != .playing {
            AppLog.ui.info("Home willDisplay resumes current index=\(index, privacy: .public), state=\(String(describing: self.viewModel.currentPlayer.state), privacy: .public)")
            _ = playVideo(at: indexPath, with: videoCell)
        }

        if !hasPlayedFirstVideo, indexPath.item == 0 {
            AppLog.ui.info("Home willDisplay triggers first play index=0")
            ensureVisibleCenterVideoPlaying(reason: "firstWillDisplay")
        }
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        togglePlayPauseByUser()
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        AppLog.flicker.info("[FlickerTrace] Home scrollViewDidEndDecelerating offset=\(String(describing: scrollView.contentOffset), privacy: .public), visible=\(String(describing: self.collectionView.indexPathsForVisibleItems.map(\.item).sorted()), privacy: .public)")
        ensureVisibleCenterVideoPlaying(reason: "didEndDecelerating")
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        AppLog.flicker.info("[FlickerTrace] Home scrollViewDidEndDragging decelerate=\(decelerate, privacy: .public), offset=\(String(describing: scrollView.contentOffset), privacy: .public), visible=\(String(describing: self.collectionView.indexPathsForVisibleItems.map(\.item).sorted()), privacy: .public)")
        if !decelerate {
            ensureVisibleCenterVideoPlaying(reason: "didEndDragging")
        }
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        AppLog.flicker.info("[FlickerTrace] Home scrollViewDidEndScrollingAnimation offset=\(String(describing: scrollView.contentOffset), privacy: .public), visible=\(String(describing: self.collectionView.indexPathsForVisibleItems.map(\.item).sorted()), privacy: .public)")
        ensureVisibleCenterVideoPlaying(reason: "didEndScrollingAnimation")
    }

    private func centeredVisibleIndexPath() -> IndexPath? {
        let center = CGPoint(
            x: collectionView.contentOffset.x + collectionView.bounds.midX,
            y: collectionView.contentOffset.y + collectionView.bounds.midY
        )
        return collectionView.indexPathsForVisibleItems.min { lhs, rhs in
            guard let lhsAttributes = collectionView.layoutAttributesForItem(at: lhs),
                  let rhsAttributes = collectionView.layoutAttributesForItem(at: rhs) else {
                return lhs.item < rhs.item
            }
            let lhsDistance = abs(lhsAttributes.center.y - center.y)
            let rhsDistance = abs(rhsAttributes.center.y - center.y)
            return lhsDistance < rhsDistance
        }
    }

    func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        AppLog.flicker.info("[FlickerTrace] Home didEndDisplaying index=\(indexPath.item, privacy: .public), cell=\(String(ObjectIdentifier(cell).hashValue, radix: 16), privacy: .public), currentIndex=\(String(describing: self.viewModel.currentPlayingIndexPath), privacy: .public), playerState=\(String(describing: self.viewModel.currentPlayer.state), privacy: .public)")
        // 全屏旋转让原 cell 离屏时，播放器已经在全屏容器中；不要暂停并清空当前索引。
        if orientationGate?.isFullscreenActive == true,
           viewModel.currentPlayingIndexPath == indexPath {
            return
        }
        viewModel.didEndDisplaying(at: indexPath)
    }
}

// MARK: - DYPlayerControlViewDelegate

extension HomeViewController: DYPlayerControlViewDelegate {

    func controlViewDidBeginDragging(_ controlView: DYPlayerControlView) {
        viewModel.isDraggingProgress = true
        viewModel.pauseCurrent()
    }

    func controlView(_ controlView: DYPlayerControlView, didSeekTo time: Double, isPrecise: Bool) {
        viewModel.seekCurrent(to: time, isPrecise: isPrecise) { [weak self] finished in
            guard let self = self, isPrecise && finished else { return }
            self.viewModel.resumeCurrent()
        }
    }

    func controlViewDidTapPlayPause(_ controlView: DYPlayerControlView) {
        togglePlayPauseByUser()
    }

    func controlViewDidTapRetry(_ controlView: DYPlayerControlView) {
        guard let indexPath = viewModel.currentPlayingIndexPath else {
            AppLog.ui.warning("Home retry ignored: current index is unavailable")
            return
        }
        let cell = (collectionView.cellForItem(at: indexPath) as? VideoCell) ?? currentPlayingCell
        guard let cell = cell, cell.controlView === controlView else {
            AppLog.ui.warning("Home retry ignored: current player cell is unavailable, index=\(indexPath.item, privacy: .public)")
            return
        }

        // 重试是用户主动恢复播放，清除暂停意图，避免中心播放逻辑拦截本次重建。
        isUserPaused = false
        controlView.updateCenterBtnState(.preparing)
        viewModel.retryVideo(at: indexPath, containerView: cell.playerContainerView)
        AppLog.ui.info("Home user tapped retry index=\(indexPath.item, privacy: .public)")
    }

    /// 用户主动播放/暂停：记录用户意图，自动播放路径不得覆盖
    private func togglePlayPauseByUser() {
        viewModel.togglePlayPause()
        isUserPaused = viewModel.currentPlayer.state != .playing
        AppLog.ui.info("Home user toggled play/pause, isUserPaused=\(self.isUserPaused, privacy: .public), state=\(String(describing: self.viewModel.currentPlayer.state), privacy: .public)")
    }

    func controlViewDidTapFullscreen(_ controlView: DYPlayerControlView) {
        guard let indexPath = viewModel.currentPlayingIndexPath else { return }
        presentFullscreen(for: indexPath)
    }

    func controlViewDidBeginFastPlay(_ controlView: DYPlayerControlView) {
        let player = viewModel.currentPlayer
        if player.state != .playing { player.resume() }
        viewModel.setCurrentPlaybackRate(2.0)
    }

    func controlViewDidEndFastPlay(_ controlView: DYPlayerControlView) {
        viewModel.setCurrentPlaybackRate(1.0)
    }
}

// MARK: - UIGestureRecognizerDelegate

extension HomeViewController: UIGestureRecognizerDelegate {
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        return (navigationController?.viewControllers.count ?? 0) > 1
    }
}
