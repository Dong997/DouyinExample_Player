import UIKit

/// 播放编排边界：列表（Home）持有实现并向下注入，详情 / 全屏只依赖协议，不读全局单例。
@MainActor
public protocol DYPlaybackCoordinating: AnyObject {
    /// 当前作为主 UI 绑定的播放器实例（与 `DYPlayerPool` 中的 current 一致）。
    var currentPlayer: DYVideoPlayer { get }
    var configuration: DYVideoPlayerConfiguration { get set }
    var preloadPercentage: Double { get set }

    func acquirePreloadPlayer() -> DYVideoPlayer?
    func promoteToCurrent(_ player: DYVideoPlayer)

    /// 注入「实例正在被使用」判定（当前播放 / 预热中 / 最近播放缓存）。
    /// 对象池在回收复用一个实例前必须先询问该判定，避免把上层的在用实例回收掉，
    /// 否则同一个实例会被两个 index 同时引用，之后一次 reset 会静默清空事件订阅。
    /// - Parameter provider: 返回 true 表示该实例在用、禁止回收；传 nil 表示只保护池内的当前主播放器。
    func setPlayerInUseProvider(_ provider: ((DYVideoPlayer) -> Bool)?)

    func play(url: URL, in view: UIView, seekTo: TimeInterval?)
    func playWithCache(originalURL: URL, in view: UIView, seekTo: TimeInterval?, use targetPlayer: DYVideoPlayerSession?, forceReload: Bool)
    func preload(originalURL: URL, use targetPlayer: DYVideoPlayer)
    func applyConfiguration(_ configuration: DYVideoPlayerConfiguration)
    func pause()
    func resume()
    func stop()
    func seek(to time: TimeInterval, isPrecise: Bool, completion: ((Bool) -> Void)?)
}

extension DYPlayerManager: DYPlaybackCoordinating {
    public var currentPlayer: DYVideoPlayer { player }
}

/// 对外统一入口：组合「对象池」与「播放 / 缓存服务」。
///
/// **线程契约**：须在主线程使用（`@MainActor`）。新代码可直接使用 `DYPlayerPool.shared` 与 `DYPlaybackService.shared`。
@MainActor
public final class DYPlayerManager {

    /// 全局单例访问入口（保留给未走组合根的调用点；组合根应显式构造并注入）。
    public static let shared = DYPlayerManager(pool: .shared, playback: .shared)

    private let pool: DYPlayerPool
    private let playback: DYPlaybackService

    public var player: DYVideoPlayer {
        pool.player
    }

    public var preloadPercentage: Double {
        get { playback.preloadPercentage }
        set { playback.preloadPercentage = newValue }
    }

    public var configuration: DYVideoPlayerConfiguration {
        get { playback.configuration }
        set {
            playback.configuration = newValue
            pool.applyConfigurationToAll(playback.configuration)
        }
    }

    /// - Parameters:
    ///   - pool: 播放器实例池
    ///   - playback: 播放 / 缓存服务（与本实例共享同一对象池）
    public init(pool: DYPlayerPool, playback: DYPlaybackService) {
        self.pool = pool
        self.playback = playback
    }

    // MARK: - Pool

    /// 若返回 `nil`，表示没有独立预加载槽位，仅适合跳过预加载；若要立刻播放入口请使用 `player` 或 `acquirePreloadPlayer() ?? player`。
    public func acquirePreloadPlayer() -> DYVideoPlayer? {
        let player = pool.acquirePreloadPlayer()
        if let player = player {
            playback.configure(player)
        }
        return player
    }

    public func promoteToCurrent(_ player: DYVideoPlayer) {
        pool.promoteToCurrent(player)
        playback.configure(player)
    }

    public func setPlayerInUseProvider(_ provider: ((DYVideoPlayer) -> Bool)?) {
        pool.inUseProvider = provider
    }

    // MARK: - Playback

    public func play(url: URL, in view: UIView, seekTo: TimeInterval? = nil) {
        playback.play(url: url, in: view, seekTo: seekTo)
    }

    public func playWithCache(
        originalURL: URL,
        in view: UIView,
        seekTo: TimeInterval? = nil,
        use targetPlayer: DYVideoPlayerSession? = nil,
        forceReload: Bool = false
    ) {
        playback.playWithCache(originalURL: originalURL, in: view, seekTo: seekTo, use: targetPlayer, forceReload: forceReload)
    }

    /// 使用指定播放器实例对资源做 `prepare`（会走缓存代理）。列表邻条预取应优先用 `VideoPreloadManager` + `VideoCacheManager.preload`，避免与 HTTP Range 预拉重复；本方法保留给需要「播放器已就绪」的场景。
    public func preload(originalURL: URL, use targetPlayer: DYVideoPlayer) {
        playback.preload(originalURL: originalURL, use: targetPlayer)
    }

    public func applyConfiguration(_ configuration: DYVideoPlayerConfiguration) {
        self.configuration = configuration
    }

    public func pause() {
        playback.pause()
    }

    public func resume() {
        playback.resume()
    }

    public func stop() {
        playback.stop()
    }

    public func seek(to time: TimeInterval, isPrecise: Bool = true, completion: ((Bool) -> Void)? = nil) {
        playback.seek(to: time, isPrecise: isPrecise, completion: completion)
    }
}
