import Foundation
import Combine
import UIKit

/// 播放器协调器状态变更事件
/// 用于将播放器内部状态变化以枚举形式通知外部，避免外部直接监听多个 @Published 属性
enum PlayerCoordinatorEvent {
    case stateChanged(DYPlayerState, IndexPath)
    case progressUpdated(progress: Double, currentTime: Double, totalTime: Double, IndexPath)
    case bufferUpdated(Double, IndexPath)
    case error(Error?, IndexPath)
    case finished(IndexPath)
    case videoSizeChanged(CGSize, IndexPath)
}

/// 播放编排门面。
///
/// 业务层（`HomeViewModel`）只依赖这个协议，不依赖 `PlayerCoordinator` 具体类型：
/// - 状态与事件通道（`currentPlayingIndexPathPublisher` / `eventPublisher`）一并暴露；
/// - 播放器只以 `DYVideoPlayerSession` 协议类型对外，避免把内核细节透传给 UI 层；
/// - 预加载播放器的就绪标志通过 `DYVideoPlayerPreloadable` 暴露，控制器不再读内核内部字段。
@MainActor
protocol PlaybackCoordinating: AnyObject {
    /// 当前主播放器（业务层只需要会话能力：状态 / 进度 / 容器迁移）
    var currentPlayer: DYVideoPlayerSession { get }
    /// 当前播放索引
    var currentPlayingIndexPath: IndexPath? { get }
    /// 当前播放索引变化流
    var currentPlayingIndexPathPublisher: AnyPublisher<IndexPath?, Never> { get }
    /// 播放事件流（状态 / 进度 / 缓冲 / 错误 / 完成 / 尺寸）
    var eventPublisher: PassthroughSubject<PlayerCoordinatorEvent, Never> { get }

    func playVideo(at indexPath: IndexPath, video: VideoModel, containerView: UIView, videos: [VideoModel], forceReload: Bool)
    func retryVideo(at indexPath: IndexPath, video: VideoModel, containerView: UIView, videos: [VideoModel])
    func pauseCurrent()
    func resumeCurrent()
    func togglePlayPause()
    func seekCurrent(to time: TimeInterval, isPrecise: Bool, completion: ((Bool) -> Void)?)
    func setCurrentPlaybackRate(_ rate: Float)
    func setCurrentVideoGravity(_ gravity: DYVideoGravity)
    func applyConfiguration(_ configuration: DYVideoPlayerConfiguration)
    func saveResumeTime(for indexPath: IndexPath?)
    func restorePlayer(at indexPath: IndexPath, containerView: UIView, video: VideoModel)
    func restoreAfterFullscreen(at indexPath: IndexPath, containerView: UIView, video: VideoModel)
    func bindPreloadedPlayerIfNeeded(at index: Int, containerView: UIView, video: VideoModel) -> DYVideoPlayerSession?
    func didEndDisplaying(at indexPath: IndexPath)
}

/// 播放器协调器
/// 从 HomeViewController 中抽取的播放器生命周期管理逻辑
/// 职责：
/// 1. 管理播放器实例池（playerMap）的创建、复用、回收
/// 2. 协调播放/暂停/Seek/倍速等播放控制
/// 3. 处理播放器容器视图迁移（列表 ↔ 全屏）
/// 4. 通过 Combine Publisher 将播放器事件通知外部
///
/// 设计原则：
/// - 所有播放器操作通过注入的 `DYPlaybackCoordinating` 协议执行，不直接访问全局单例
/// - `DYPlayerPool` 仅作为底层对象池，本层在其之上维护索引到播放器的映射关系
/// - 预加载策略调度由上层 `HomeViewModel` 统一管理，本层不参与
@MainActor
class PlayerCoordinator: NSObject, PlaybackCoordinating {

    // MARK: - Published State

    /// 当前正在播放的 IndexPath
    @Published private(set) var currentPlayingIndexPath: IndexPath?

    /// 当前正在播放的视频唯一标识，用于 ResumeTimeStore 的 key
    private var currentVideoID: String?

    /// 播放器事件流，外部通过 sink 订阅即可收到所有播放器回调
    let eventPublisher = PassthroughSubject<PlayerCoordinatorEvent, Never>()

    // MARK: - Properties

    /// 播放器实例映射表，key 为视频在列表中的索引
    /// 在 DYPlayerPool 之上提供索引级别的播放器追踪能力
    private var playerMap: [Int: DYVideoPlayer] = [:]

    /// 事件订阅句柄表（key 为播放器实例身份）。
    ///
    /// 统一挂载/卸载入口：`subscribe(to:)` / `unsubscribe(from:)`，
    /// 句柄释放即自动从多播注销，不再在各处手写 `multicastDelegate.add/remove`。
    private var playerSubscriptions: [ObjectIdentifier: DYVideoPlayerSubscription] = [:]

    /// 播放编排服务，通过协议注入，不再直接访问 DYPlayerManager.shared
    private let playback: DYPlaybackCoordinating

    /// 重试策略处理器
    private let retryHandler: PlaybackRetryHandler

    /// 播放恢复时间存储（与 HomeViewModel 共享同一实例）
    private let resumeTimeStore: ResumeTimeStore

    /// 网络状态监听器
    private let networkMonitor: NetworkMonitor

    /// Combine 订阅集合
    private var cancellables = Set<AnyCancellable>()

    /// 最近一次播放失败的信息，用于网络恢复后重试
    private var lastFailureInfo: (indexPath: IndexPath, video: VideoModel?, containerView: UIView?, videos: [VideoModel])?

    /// 最近一次成功发起播放的上下文，用于错误时记录重试所需信息
    private var lastPlayContext: (indexPath: IndexPath, video: VideoModel, containerView: UIView, videos: [VideoModel])?

    /// 延迟暂停的旧播放器引用（双播放器交替策略核心）
    /// 新播放器启动前不立即暂停旧播放器，避免切换时出现黑屏
    /// 当新播放器进入 .playing 状态后，再暂停此引用指向的旧播放器
    private var pendingPausePlayer: DYVideoPlayer?

    /// 最近播放过的播放器缓存（暂停但未 stop，回滑时可快速恢复）
    /// 按淘汰顺序排列，最旧的在前、最新在后
    /// 避免回滑 1~2 个位置时需要重新加载视频，实现抖音风格的快速回滑体验
    private var recentlyPlayedCache: [(index: Int, player: DYVideoPlayer)] = []

    /// 最近播放缓存的最大容量（超出时淘汰最旧的，stop+reset 归还对象池）
    private let maxRecentlyPlayedCount = 2

    /// 播放器级预热延迟任务。快速滑动时会被新的播放索引取消，只保留字节级预缓存。
    private var pendingPlayerPreloadTask: Task<Void, Never>?

    /// 当前播放稳定多久后再做 AVPlayer/AVPlayerItem 预热。
    private let playerPreloadDelayNanos: UInt64 = 350_000_000

    /// 当前"主"播放器的便捷访问，通过注入的 playback 协议获取。
    /// 协议面只暴露会话能力（业务层不应看到具体内核类型）。
    var currentPlayer: DYVideoPlayerSession {
        return playback.currentPlayer
    }

    /// 内核层内部使用的具体实例（对象池只会产出 `DYVideoPlayer`）
    private var currentPlayerInstance: DYVideoPlayer {
        return playback.currentPlayer
    }

    /// 当前播放索引变化流（供业务层订阅，避免直接读 `$currentPlayingIndexPath`）
    var currentPlayingIndexPathPublisher: AnyPublisher<IndexPath?, Never> {
        return $currentPlayingIndexPath.eraseToAnyPublisher()
    }

    // MARK: - Initialization

    /// 初始化播放器协调器
    /// - Parameters:
    ///   - playback: 播放编排服务，组合对象池与缓存代理能力
    ///   - cache: 缓存黑名单服务，用于重试策略
    ///   - configuration: 播放器模块统一配置（重试次数 / 退避基数与倍数）
    ///   - resumeTimeStore: 播放恢复时间存储
    ///   - networkMonitor: 网络状态监听器
    init(
        playback: DYPlaybackCoordinating,
        cache: VideoCacheBlacklisting,
        configuration: PlayerKitConfiguration = .default,
        resumeTimeStore: ResumeTimeStore = ResumeTimeStore(),
        networkMonitor: NetworkMonitor
    ) {
        self.playback = playback
        self.retryHandler = PlaybackRetryHandler(
            cache: cache,
            maxRetryCount: configuration.retry.maxCount,
            baseBackoffDelay: configuration.retry.baseBackoff,
            backoffMultiplier: configuration.retry.backoffMultiplier
        )
        self.resumeTimeStore = resumeTimeStore
        self.networkMonitor = networkMonitor
        super.init()
        // 把「实例是否在用」的所有权判定交给对象池：池不认识 playerMap / 最近播放缓存，必须靠回调打通
        playback.setPlayerInUseProvider { [weak self] player in
            guard let self else { return false }   // coordinator 已销毁：其映射表随之失效，池按未在用处理，避免无限新建
            return self.isPlayerInUse(player)
        }
        bindNetworkStatus()
    }

    // MARK: - Network Recovery

    /// 绑定网络状态监听，网络恢复后自动重试失败的播放
    private func bindNetworkStatus() {
        networkMonitor.$status
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self = self else { return }
                if case .connected = status {
                    self.retryHandler.clearTransientBlacklists()
                    self.retryOnNetworkRecovery()
                }
            }
            .store(in: &cancellables)
    }

    /// 网络恢复后重试最近一次失败的播放
    private func retryOnNetworkRecovery() {
        guard let failure = lastFailureInfo else { return }
        lastFailureInfo = nil

        guard failure.indexPath == currentPlayingIndexPath,
              let video = failure.video,
              let containerView = failure.containerView else { return }

        retryHandler.reset(for: video.videoURL)
        AppLog.player.info("Network recovered, retrying playback at index \(failure.indexPath.item, privacy: .public)")
        playVideo(at: failure.indexPath, video: video, containerView: containerView, videos: failure.videos, forceReload: true)
    }

    deinit {
        // deinit 是 nonisolated 上下文，不能调用 main actor 隔离的 unsubscribe(from:)。
        // 订阅句柄随 playerSubscriptions 一起释放，DYVideoPlayerSubscription.deinit 会自动注销，
        // 这里只负责把播放器停掉并归还对象池。
        pendingPlayerPreloadTask?.cancel()
        recentlyPlayedCache.forEach {
            $0.player.stop()
            $0.player.reset()
        }
        playerMap.values.forEach {
            $0.stop()
            $0.reset()
        }
    }

    // MARK: - Play Control

    /// 在指定容器视图中播放视频
    /// - Parameters:
    ///   - indexPath: 视频在列表中的位置
    ///   - video: 视频模型
    ///   - containerView: 承载播放器画面的视图
    ///   - videos: 完整视频列表（用于预加载播放器管理）
    ///   - forceReload: 是否强制重建 AVPlayerItem（失败重试 / 网络恢复重试传 true，正常播放传 false 以保留同 URL 快路径）
    func playVideo(at indexPath: IndexPath, video: VideoModel, containerView: UIView, videos: [VideoModel], forceReload: Bool = false) {
        let index = indexPath.item
        AppLog.flicker.info("[FlickerTrace] Coordinator playVideo begin index=\(index, privacy: .public), currentIndex=\(String(describing: self.currentPlayingIndexPath), privacy: .public), currentPlayer=\(self.playerIdentity(self.currentPlayer), privacy: .public), currentPlayerState=\(String(describing: self.currentPlayer.state), privacy: .public), currentContainerSet=\(self.currentPlayer.containerView != nil, privacy: .public), targetContainer=\(String(ObjectIdentifier(containerView).hashValue, radix: 16), privacy: .public), url=\(video.videoURL.lastPathComponent, privacy: .public)")

        // 双播放器交替策略：先暂停上一次延迟暂停的旧播放器（快速连续滑动场景）
        if let pendingPausePlayer = pendingPausePlayer {
            AppLog.flicker.info("[FlickerTrace] Coordinator pause previous pending player before switch player=\(self.playerIdentity(pendingPausePlayer), privacy: .public), state=\(String(describing: pendingPausePlayer.state), privacy: .public)")
            pendingPausePlayer.pause()
        }
        pendingPausePlayer = nil

        // 记录旧播放器引用，但不立即暂停 —— 等新播放器启动后再停旧
        let previousIndex = currentPlayingIndexPath?.item
        let previousPlayer: DYVideoPlayer? = (currentPlayingIndexPath != indexPath) ? currentPlayerInstance : nil
        if let current = currentPlayingIndexPath, current != indexPath {
            saveResumeTime(for: current)
        }

        currentPlayingIndexPath = indexPath
        currentVideoID = video.id
        lastPlayContext = (indexPath, video, containerView, videos)
        lastFailureInfo = nil
        retryHandler.reset()

        if let stale = playerMap[index], !stale.isPlaying(url: video.videoURL) {
            removeMapping(for: index, player: stale)
        }

        let player: DYVideoPlayer
        if let existing = playerMap[index], existing.isPlaying(url: video.videoURL) {
            player = existing
            assignPlayer(player, to: index)
            AppLog.flicker.info("[FlickerTrace] Coordinator use existing player index=\(index, privacy: .public), player=\(self.playerIdentity(player), privacy: .public), state=\(String(describing: player.state), privacy: .public), currentURL=\(String(describing: player.currentURL?.absoluteString), privacy: .public), readyForDisplay=\(player.isReadyForDisplay, privacy: .public), preloadedReady=\(player.isPreloadedAndReady, privacy: .public)")
        } else if let cached = takeFromRecentlyPlayedCache(index: index) {
            // 缓存命中：播放器已加载该视频，直接复用（回滑快速恢复）
            if cached.isPlaying(url: video.videoURL) {
                player = cached
                assignPlayer(player, to: index)
            } else {
                cached.stop()
                cached.reset()
                player = playback.acquirePreloadPlayer() ?? currentPlayerInstance
                assignPlayer(player, to: index)
            }
            AppLog.flicker.info("[FlickerTrace] Coordinator use recently cached player index=\(index, privacy: .public), player=\(self.playerIdentity(player), privacy: .public), state=\(String(describing: player.state), privacy: .public), currentURL=\(String(describing: player.currentURL?.absoluteString), privacy: .public), readyForDisplay=\(player.isReadyForDisplay, privacy: .public), preloadedReady=\(player.isPreloadedAndReady, privacy: .public)")
        } else if let acquired = playback.acquirePreloadPlayer() {
            // 池可能回收了 recentlyPlayedCache 中的播放器，清理悬垂引用防止后续误杀
            removeStaleCacheEntries(for: acquired)
            player = acquired
            assignPlayer(player, to: index)
            AppLog.flicker.info("[FlickerTrace] Coordinator acquired pool player index=\(index, privacy: .public), player=\(self.playerIdentity(player), privacy: .public), state=\(String(describing: player.state), privacy: .public), readyForDisplay=\(player.isReadyForDisplay, privacy: .public), preloadedReady=\(player.isPreloadedAndReady, privacy: .public)")
        } else {
            player = currentPlayerInstance
            assignPlayer(player, to: index)
            AppLog.flicker.warning("[FlickerTrace] Coordinator fallback to currentPlayer index=\(index, privacy: .public), player=\(self.playerIdentity(player), privacy: .public), state=\(String(describing: player.state), privacy: .public), readyForDisplay=\(player.isReadyForDisplay, privacy: .public), preloadedReady=\(player.isPreloadedAndReady, privacy: .public)")
        }

        playback.promoteToCurrent(player)
        subscribe(to: player)

        if player.isPlaying(url: video.videoURL), player.containerView !== containerView {
            AppLog.flicker.info("[FlickerTrace] Coordinator update container before play index=\(index, privacy: .public), player=\(self.playerIdentity(player), privacy: .public), oldContainerSet=\(player.containerView != nil, privacy: .public), targetContainer=\(String(ObjectIdentifier(containerView).hashValue, radix: 16), privacy: .public)")
            player.updateContainer(containerView)
        }

        // 仅当新旧播放器是不同实例时才启用延迟暂停
        // 同一实例复用时 play() 内部会 stop() 旧资源，无需延迟
        let isSeamlessSwitch = previousPlayer != nil && previousPlayer !== player
        if isSeamlessSwitch {
            AppLog.flicker.info("[FlickerTrace] Coordinator defer previous pause previousIndex=\(String(describing: previousIndex), privacy: .public), oldPlayer=\(previousPlayer.map { self.playerIdentity($0) } ?? "nil", privacy: .public), newPlayer=\(self.playerIdentity(player), privacy: .public)")
            pendingPausePlayer = previousPlayer
        } else {
            if let previousPlayer = previousPlayer {
                AppLog.flicker.info("[FlickerTrace] Coordinator immediate previous pause previousIndex=\(String(describing: previousIndex), privacy: .public), oldPlayer=\(self.playerIdentity(previousPlayer), privacy: .public), newPlayer=\(self.playerIdentity(player), privacy: .public)")
            }
            previousPlayer?.pause()
        }

        let resumeTime = resumeTimeStore.resumeTime(for: video.id)
        if resumeTime > 0 {
            AppLog.player.info("Coordinator request play index=\(index, privacy: .public), resumeTime=\(resumeTime, privacy: .public), forceReload=\(forceReload, privacy: .public)")
            playback.playWithCache(originalURL: video.videoURL, in: containerView, seekTo: resumeTime, use: player, forceReload: forceReload)
        } else {
            AppLog.player.info("Coordinator request play index=\(index, privacy: .public), resumeTime=nil, forceReload=\(forceReload, privacy: .public)")
            playback.playWithCache(originalURL: video.videoURL, in: containerView, seekTo: nil, use: player, forceReload: forceReload)
        }

        // 预加载就绪的播放器已渲染首帧，attach 后画面立即可见
        // 此时可以安全地立即暂停旧播放器（新画面已展示，不会黑屏）
        if isSeamlessSwitch, player.isPreloadedAndReady {
            AppLog.flicker.info("[FlickerTrace] Coordinator preloaded player ready, pause pending immediately index=\(index, privacy: .public), player=\(self.playerIdentity(player), privacy: .public)")
            pendingPausePlayer?.pause()
            pendingPausePlayer = nil
        }

        managePreloadPlayers(currentIndex: index, previousIndex: previousIndex, videos: videos)
    }

    /// 用户主动重试：清理该视频因网络/代理失败留下的黑名单，再强制重建播放器资源。
    func retryVideo(at indexPath: IndexPath, video: VideoModel, containerView: UIView, videos: [VideoModel]) {
        retryHandler.reset(for: video.videoURL)
        AppLog.player.info("Coordinator manual retry index=\(indexPath.item, privacy: .public), url=\(video.videoURL.lastPathComponent, privacy: .public)")
        playVideo(at: indexPath, video: video, containerView: containerView, videos: videos, forceReload: true)
    }

    /// 暂停当前播放器
    func pauseCurrent() {
        currentPlayer.pause()
    }

    /// 恢复当前播放器
    func resumeCurrent() {
        currentPlayer.resume()
    }

    /// 当前播放器 Seek
    func seekCurrent(to time: TimeInterval, isPrecise: Bool = true, completion: ((Bool) -> Void)? = nil) {
        currentPlayer.seek(to: time, isPrecise: isPrecise, completion: completion)
    }

    /// 设置当前播放器倍速
    func setCurrentPlaybackRate(_ rate: Float) {
        var configuration = playback.configuration
        configuration.playbackRate = rate
        playback.applyConfiguration(configuration)
    }

    /// 设置当前播放器画面填充模式
    func setCurrentVideoGravity(_ gravity: DYVideoGravity) {
        var configuration = playback.configuration
        configuration.videoGravity = gravity
        playback.applyConfiguration(configuration)
    }

    /// 应用播放器配置到当前播放编排层
    func applyConfiguration(_ configuration: DYVideoPlayerConfiguration) {
        playback.applyConfiguration(configuration)
    }

    /// 切换当前播放器播放/暂停
    func togglePlayPause() {
        if currentPlayer.state == .playing {
            currentPlayer.pause()
        } else {
            currentPlayer.resume()
        }
    }

    /// 保存当前播放进度（用于页面切换时记录恢复点）
    /// 使用视频唯一 ID 而非列表索引，列表插入/删除/排序后仍能正确恢复
    func saveResumeTime(for indexPath: IndexPath?) {
        guard indexPath != nil, let videoID = currentVideoID else { return }
        let time = currentPlayer.currentTime
        resumeTimeStore.update(videoID: videoID, time: time)
    }

    // MARK: - Player Restoration

    /// 检查并恢复播放器到指定容器（从详情页/全屏返回时调用）
    /// - Parameters:
    ///   - indexPath: 目标位置
    ///   - containerView: 承载视图
    ///   - video: 视频模型
    func restorePlayer(at indexPath: IndexPath, containerView: UIView, video: VideoModel) {
        let player = currentPlayer
        subscribe(to: player)

        if player.containerView !== containerView {
            if player.isPlaying(url: video.videoURL) {
                player.updateContainer(containerView)
                if player.state != .playing {
                    player.resume()
                }
            } else {
                playback.playWithCache(originalURL: video.videoURL, in: containerView, seekTo: nil, use: nil, forceReload: false)
            }
        } else {
            if player.state != .playing {
                player.resume()
            }
        }
    }

    /// 全屏退出后恢复播放器到指定容器
    /// - Parameters:
    ///   - indexPath: 目标位置
    ///   - containerView: 承载视图
    ///   - video: 视频模型
    func restoreAfterFullscreen(at indexPath: IndexPath, containerView: UIView, video: VideoModel) {
        let player = currentPlayer
        let currentTime = player.currentTime
        subscribe(to: player)
        if player.isPlaying(url: video.videoURL) {
            player.updateContainer(containerView)
            if player.state != .playing {
                player.resume()
            }
        } else {
            playback.playWithCache(originalURL: video.videoURL, in: containerView, seekTo: currentTime, use: nil, forceReload: false)
        }
        currentPlayingIndexPath = indexPath
        currentVideoID = video.id
    }

    // MARK: - Preload Management

    /// 管理播放器级预热：保留当前索引与滑动方向上的下一屏，超出范围的移入最近播放缓存（暂停不销毁）。
    ///
    /// 字节级预缓存由 `VideoPreloadManager` 负责当前前后窗口；这里仅对“最可能马上切到”的一条做
    /// AVPlayer/AVPlayerItem 预热，避免前后两条同时走播放器 prepare 与缓存 Range 预拉造成重复资源占用。
    /// 回滑已播放过的视频时优先命中最近播放缓存，未命中时仍可受益于字节级预缓存。
    /// - Parameters:
    ///   - currentIndex: 当前播放索引
    ///   - previousIndex: 上一次播放索引，用于判断滑动方向；首次播放默认预热下一条
    ///   - videos: 完整视频列表
    func managePreloadPlayers(currentIndex: Int, previousIndex: Int?, videos: [VideoModel]) {
        var keepIndices = Set([currentIndex])
        let predictedIndex = predictedPreloadIndex(currentIndex: currentIndex, previousIndex: previousIndex, videos: videos)
        if let predictedIndex = predictedIndex {
            keepIndices.insert(predictedIndex)
        }

        let keysToRemove = playerMap.keys.filter { !keepIndices.contains($0) }
        for key in keysToRemove {
            if let p = playerMap.removeValue(forKey: key) {
                if p !== currentPlayer {
                    unsubscribe(from: p)
                    p.pause()
                    // 移入最近播放缓存而非 stop+reset，回滑时可直接复用
                    recentlyPlayedCache.removeAll { $0.index == key }
                    recentlyPlayedCache.append((index: key, player: p))
                    AppLog.player.info("Coordinator move player to recentCache index=\(key, privacy: .public), player=\(self.playerIdentity(p), privacy: .public), recent=\(self.recentCacheDebugDescription(), privacy: .public)")
                }
            }
        }

        // 淘汰超出容量的缓存条目，stop+reset 归还对象池
        trimRecentlyPlayedCache()

        AppLog.player.info("Coordinator preload policy currentIndex=\(currentIndex, privacy: .public), previousIndex=\(String(describing: previousIndex), privacy: .public), predicted=\(String(describing: predictedIndex), privacy: .public), keep=\(self.indexSetDescription(keepIndices), privacy: .public), map=\(self.playerMapDebugDescription(), privacy: .public), recent=\(self.recentCacheDebugDescription(), privacy: .public)")

        schedulePlayerPreloadIfNeeded(predictedIndex: predictedIndex, currentIndex: currentIndex, videos: videos)
    }

    /// 根据播放索引变化推断下一次最可能进入的页面：下滑/首次播放预热后一条，上滑预热前一条。
    private func predictedPreloadIndex(currentIndex: Int, previousIndex: Int?, videos: [VideoModel]) -> Int? {
        let direction: Int
        if let previousIndex = previousIndex, currentIndex < previousIndex {
            direction = -1
        } else {
            direction = 1
        }

        let candidate = currentIndex + direction
        guard videos.indices.contains(candidate) else { return nil }
        return candidate
    }

    private func schedulePlayerPreloadIfNeeded(predictedIndex: Int?, currentIndex: Int, videos: [VideoModel]) {
        pendingPlayerPreloadTask?.cancel()

        guard let predictedIndex = predictedIndex else {
            AppLog.player.debug("Coordinator player preload skipped: no predicted index")
            return
        }

        let snapshotVideos = videos
        pendingPlayerPreloadTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: self?.playerPreloadDelayNanos ?? 350_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self = self,
                      self.currentPlayingIndexPath?.item == currentIndex,
                      snapshotVideos.indices.contains(predictedIndex) else { return }
                AppLog.player.info("Coordinator delayed player preload fire currentIndex=\(currentIndex, privacy: .public), predicted=\(predictedIndex, privacy: .public)")
                self.preloadVideo(at: predictedIndex, videos: snapshotVideos)
                self.pendingPlayerPreloadTask = nil
            }
        }
        AppLog.player.info("Coordinator delayed player preload scheduled currentIndex=\(currentIndex, privacy: .public), predicted=\(predictedIndex, privacy: .public)")
    }

    /// 淘汰最近播放缓存中超出容量的旧条目
    /// 被淘汰的播放器执行 stop+reset，归还给 DYPlayerPool 作为空闲实例复用
    /// 安全检查：跳过仍在 playerMap 中或为 currentPlayer 的条目（防止悬垂引用导致误杀）
    private func trimRecentlyPlayedCache() {
        while recentlyPlayedCache.count > maxRecentlyPlayedCount {
            let entry = recentlyPlayedCache[0]
            if isPlayerInUse(entry.player) {
                // 播放器已被复用，从缓存中移除条目但不 stop（避免杀死在用播放器）
                recentlyPlayedCache.remove(at: 0)
            } else {
                AppLog.player.info("Coordinator evict recentCache index=\(entry.index, privacy: .public), player=\(self.playerIdentity(entry.player), privacy: .public)")
                entry.player.stop()
                entry.player.reset()
                recentlyPlayedCache.remove(at: 0)
            }
        }
    }

    /// 统一挂载订阅：同一实例重复调用不会重复注册
    private func subscribe(to player: DYVideoPlayerSession) {
        let key = ObjectIdentifier(player)
        guard playerSubscriptions[key] == nil else { return }
        playerSubscriptions[key] = player.multicastDelegate.subscribe(self)
    }

    /// 统一卸载订阅：句柄释放时自动从多播注销
    private func unsubscribe(from player: DYVideoPlayerSession) {
        playerSubscriptions.removeValue(forKey: ObjectIdentifier(player))
    }

    /// 检查播放器是否正在使用中（当前播放、预热中的 playerMap、待暂停的旧播放器、最近播放缓存）
    /// - Parameter player: 待检查的播放器实例
    /// - Returns: 是否正在使用
    private func isPlayerInUse(_ player: DYVideoPlayer) -> Bool {
        if player === currentPlayer { return true }
        if player === pendingPausePlayer { return true }
        if playerMap.values.contains(where: { $0 === player }) { return true }
        if recentlyPlayedCache.contains(where: { $0.player === player }) { return true }
        return false
    }

    /// 清理 recentlyPlayedCache 中指向指定播放器实例的所有条目
    /// 在 acquirePreloadPlayer() 返回播放器后调用，防止池回收的播放器仍在 cache 中留下悬垂引用
    /// - Parameter player: 需要清理的播放器实例
    private func removeStaleCacheEntries(for player: DYVideoPlayer) {
        recentlyPlayedCache.removeAll { $0.player === player }
    }

    /// 从最近播放缓存中取出指定索引的播放器（命中则移除，未命中返回 nil）
    /// - Parameter index: 视频索引
    /// - Returns: 缓存命中的播放器，或 nil
    private func takeFromRecentlyPlayedCache(index: Int) -> DYVideoPlayer? {
        guard let idx = recentlyPlayedCache.firstIndex(where: { $0.index == index }) else { return nil }
        return recentlyPlayedCache.remove(at: idx).player
    }

    /// 预加载指定位置的视频
    /// 优先从最近播放缓存复用（回滑场景），其次从对象池获取
    /// - Parameters:
    ///   - index: 视频索引
    ///   - videos: 完整视频列表
    func preloadVideo(at index: Int, videos: [VideoModel]) {
        guard videos.indices.contains(index) else { return }
        if let existing = playerMap[index] {
            if existing.isPlaying(url: videos[index].videoURL) {
                return
            }
            // 同一索引上的旧播放器已经属于另一条视频，不能继续作为预加载结果返回。
            removeMapping(for: index, player: existing)
        }

        // 缓存命中：播放器已加载该视频，直接移回 playerMap（无需重新加载）
        if let cached = takeFromRecentlyPlayedCache(index: index) {
            guard cached.isPlaying(url: videos[index].videoURL) else {
                cached.stop()
                cached.reset()
                return preloadVideo(at: index, videos: videos)
            }
            assignPlayer(cached, to: index)
            subscribe(to: cached)
            AppLog.player.info("Coordinator preload hit recentCache index=\(index, privacy: .public), player=\(self.playerIdentity(cached), privacy: .public), map=\(self.playerMapDebugDescription(), privacy: .public)")
            return
        }

        // 缓存未命中：从对象池获取播放器实例
        // acquirePreloadPlayer 内部会按 LRU 淘汰池中暂停/空闲的播放器
        guard let player = playback.acquirePreloadPlayer() else { return }

        // 池可能回收了 recentlyPlayedCache 中的播放器，清理悬垂引用防止后续误杀
        removeStaleCacheEntries(for: player)

        assignPlayer(player, to: index)

        let video = videos[index]
        AppLog.player.info("Coordinator preload prepare index=\(index, privacy: .public), url=\(video.videoURL.lastPathComponent, privacy: .public), player=\(self.playerIdentity(player), privacy: .public), playerState=\(String(describing: player.state), privacy: .public), map=\(self.playerMapDebugDescription(), privacy: .public)")
        playback.preload(originalURL: video.videoURL, use: player)
    }

    private func playerMapDebugDescription() -> String {
        let entries = playerMap.keys.sorted().compactMap { index -> String? in
            guard let player = playerMap[index] else { return nil }
            let marker = player === currentPlayer ? "*" : ""
            return "\(index):\(marker)\(playerIdentity(player)):\(String(describing: player.state))"
        }
        return "[" + entries.joined(separator: ",") + "]"
    }

    /// 一个播放器实例只能归属于一个视频索引。播放器池复用实例时，
    /// 先清掉旧索引，避免同一个 DYPlayerView 同时被错误 cell 认领。
    private func assignPlayer(_ player: DYVideoPlayer, to index: Int) {
        let staleIndices = playerMap.compactMap { mappedIndex, mappedPlayer in
            mappedIndex != index && mappedPlayer === player ? mappedIndex : nil
        }
        for mappedIndex in staleIndices {
            playerMap.removeValue(forKey: mappedIndex)
        }
        playerMap[index] = player
    }

    private func removeMapping(for index: Int, player: DYVideoPlayer) {
        guard playerMap[index] === player else { return }
        playerMap.removeValue(forKey: index)
        if player !== currentPlayer,
           !playerMap.values.contains(where: { $0 === player }),
           !recentlyPlayedCache.contains(where: { $0.player === player }) {
            unsubscribe(from: player)
            player.stop()
            player.reset()
        }
    }

    private func recentCacheDebugDescription() -> String {
        let entries = recentlyPlayedCache.map { entry in
            "\(entry.index):\(playerIdentity(entry.player)):\(String(describing: entry.player.state))"
        }
        return "[" + entries.joined(separator: ",") + "]"
    }

    private func indexSetDescription(_ indices: Set<Int>) -> String {
        "[" + indices.sorted().map(String.init).joined(separator: ",") + "]"
    }

    private func playerIdentity(_ player: DYVideoPlayerSession) -> String {
        String(ObjectIdentifier(player).hashValue, radix: 16)
    }

    /// 当 Cell 即将显示时，检查是否有已预加载的播放器需要绑定容器
    /// - Parameters:
    ///   - index: 视频索引
    ///   - containerView: 承载视图
    ///   - video: 视频模型
    /// - Returns: 如果有预加载播放器返回该播放器，否则返回 nil
    func bindPreloadedPlayerIfNeeded(at index: Int, containerView: UIView, video: VideoModel) -> DYVideoPlayerSession? {
        guard let player = playerMap[index] else { return nil }
        AppLog.flicker.info("[FlickerTrace] Coordinator bindPreloadedIfNeeded index=\(index, privacy: .public), player=\(self.playerIdentity(player), privacy: .public), state=\(String(describing: player.state), privacy: .public), isPlayingURL=\(player.isPlaying(url: video.videoURL), privacy: .public), readyForDisplay=\(player.isReadyForDisplay, privacy: .public), preloadedReady=\(player.isPreloadedAndReady, privacy: .public), currentContainerSet=\(player.containerView != nil, privacy: .public), targetContainer=\(String(ObjectIdentifier(containerView).hashValue, radix: 16), privacy: .public)")
        // 当前主播放器可能已经迁移到全屏/详情容器；预加载 cell 的 willDisplay
        // 只能绑定独立的预加载播放器，不能把主播放器从当前容器抢回列表。
        if player !== currentPlayer,
           player.isPlaying(url: video.videoURL),
           player.containerView !== containerView {
            player.updateContainer(containerView)
        }
        return player
    }

    /// 当 Cell 结束显示时，如果是当前播放的视频则暂停
    /// - Parameter indexPath: 视频位置
    func didEndDisplaying(at indexPath: IndexPath) {
        AppLog.flicker.info("[FlickerTrace] Coordinator didEndDisplaying index=\(indexPath.item, privacy: .public), currentIndex=\(String(describing: self.currentPlayingIndexPath), privacy: .public), currentPlayer=\(self.playerIdentity(self.currentPlayer), privacy: .public), currentState=\(String(describing: self.currentPlayer.state), privacy: .public), currentContainerSet=\(self.currentPlayer.containerView != nil, privacy: .public)")
        if currentPlayingIndexPath == indexPath {
            pendingPlayerPreloadTask?.cancel()
            pendingPlayerPreloadTask = nil
            saveResumeTime(for: indexPath)
            AppLog.flicker.info("[FlickerTrace] Coordinator didEndDisplaying pauses current index=\(indexPath.item, privacy: .public), player=\(self.playerIdentity(self.currentPlayer), privacy: .public)")
            currentPlayer.pause()
            pendingPausePlayer = nil
            currentPlayingIndexPath = nil
            currentVideoID = nil
        }
        // 清理该索引的缓存条目（Cell 已滚出屏幕）
        // 安全检查：仅当播放器不在 playerMap 中且非 currentPlayer 时才 stop+reset
        if let idx = recentlyPlayedCache.firstIndex(where: { $0.index == indexPath.item }) {
            let entry = recentlyPlayedCache.remove(at: idx)
            if !isPlayerInUse(entry.player) {
                entry.player.stop()
                entry.player.reset()
            }
        }
    }

    /// 停止并清理所有播放器
    func stopAll() {
        pendingPlayerPreloadTask?.cancel()
        pendingPlayerPreloadTask = nil
        pendingPausePlayer = nil
        recentlyPlayedCache.forEach { $0.player.stop(); $0.player.reset() }
        recentlyPlayedCache.removeAll()
        playerMap.values.forEach {
            unsubscribe(from: $0)
            $0.stop()
            $0.reset()
        }
        playerMap.removeAll()
        currentPlayingIndexPath = nil
        currentVideoID = nil
    }
}

// MARK: - DYVideoPlayerDelegate
//
// `DYVideoPlayer` 不是 main actor 隔离类型，而本协调器是；
// 用 `@preconcurrency` 声明"沿用历史同步回调语义"，避免 Swift 6 模式下
// 把协议一致性判定为跨 actor 数据竞争（Swift 5 下也不会出警告）。
extension PlayerCoordinator: @preconcurrency DYVideoPlayerDelegate {

    func player(_ player: DYVideoPlayerSession, didChangeState state: DYPlayerState) {
        AppLog.player.info("Coordinator didChangeState state=\(String(describing: state), privacy: .public), isCurrent=\(player === self.currentPlayer, privacy: .public), currentIndex=\(String(describing: self.currentPlayingIndexPath), privacy: .public), playerURL=\(String(describing: player.currentURL?.absoluteString), privacy: .public)")
        // 双播放器交替策略：新播放器进入 .playing 后，安全暂停旧播放器
        // 此时新画面已渲染，暂停旧播放器不会造成黑屏
        if state == .playing, let old = pendingPausePlayer, old !== player {
            old.pause()
            pendingPausePlayer = nil
        }
        guard player === currentPlayer, let indexPath = currentPlayingIndexPath else { return }
        eventPublisher.send(.stateChanged(state, indexPath))
    }

    func player(_ player: DYVideoPlayerSession, didUpdateProgress progress: Double, currentTime: Double, totalTime: Double) {
        guard player === currentPlayer, let indexPath = currentPlayingIndexPath else { return }
        eventPublisher.send(.progressUpdated(progress: progress, currentTime: currentTime, totalTime: totalTime, indexPath))
    }

    func player(_ player: DYVideoPlayerSession, didUpdateBuffer progress: Double) {
        guard player === currentPlayer, let indexPath = currentPlayingIndexPath else { return }
        eventPublisher.send(.bufferUpdated(progress, indexPath))
    }

    func player(_ player: DYVideoPlayerSession, didFailWithError error: Error?) {
        guard player === currentPlayer, let indexPath = currentPlayingIndexPath else { return }
        AppLog.player.error("Playback failed at index \(indexPath.item, privacy: .public): \(String(describing: error), privacy: .public)")

        if let context = lastPlayContext, context.indexPath == indexPath {
            lastFailureInfo = (indexPath: indexPath, video: context.video, containerView: context.containerView, videos: context.videos)

            let currentURL = player.currentURL ?? context.video.videoURL
            let originalURL = player.originalURL ?? context.video.videoURL

            if let retryURL = retryHandler.shouldRetry(for: error, currentURL: currentURL, originalURL: originalURL) {
                let delay = retryHandler.currentBackoffDelay()
                AppLog.player.info("Scheduling retry in \(delay, privacy: .public)s with URL: \(retryURL, privacy: .public)")
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self = self,
                          self.currentPlayingIndexPath == indexPath else { return }
                    self.playback.playWithCache(
                        originalURL: retryURL,
                        in: context.containerView,
                        seekTo: nil,
                        use: player,
                        forceReload: true
                    )
                }
                return
            }
        }

        eventPublisher.send(.error(error, indexPath))
    }

    func playerDidFinishPlaying(_ player: DYVideoPlayerSession) {
        guard player === currentPlayer, let indexPath = currentPlayingIndexPath else { return }
        eventPublisher.send(.finished(indexPath))
    }

    func player(_ player: DYVideoPlayerSession, didUpdateVideoSize size: CGSize) {
        guard player === currentPlayer, let indexPath = currentPlayingIndexPath else { return }
        eventPublisher.send(.videoSizeChanged(size, indexPath))
    }

    func player(_ player: DYVideoPlayerSession, didChangeContainerFrom oldContainer: UIView?, to newContainer: UIView?) {}
}
