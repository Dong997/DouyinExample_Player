import UIKit

/// 管理 `DYVideoPlayer` 实例的创建、复用与回收（对象池）。
///
/// **线程契约**：所有公开 API 须在主线程调用（`@MainActor`）。
@MainActor
public final class DYPlayerPool {

    public static let shared = DYPlayerPool()

    /// 当前用于 UI 展示的主播放器。
    public var player: DYVideoPlayer {
        currentPlayer
    }

    /// 池中最多保留的播放器实例数量（含当前正在使用的一个）。
    public let maxPoolSize: Int

    /// 上层注入的「实例正在被使用」判定（当前播放 / 预热中 / 最近播放缓存）。
    /// 返回 true 的实例禁止被回收复用；对象池不认识上层的 index→player 映射，必须靠该回调打通所有权边界。
    public var inUseProvider: ((DYVideoPlayer) -> Bool)?

    private var currentPlayer: DYVideoPlayer
    private var playerPool: [DYVideoPlayer] = []

    /// 新建播放器实例时使用的准备超时（秒），来自 `PlayerKitConfiguration.Playback`
    private let preparationTimeout: TimeInterval

    /// 当前播放器池状态快照，便于排查预热播放器是否被复用、淘汰或提升为主播放器。
    public var debugSnapshotDescription: String {
        let entries = playerPool.map { player in
            let marker = player === currentPlayer ? "*" : ""
            return "\(marker)\(playerIdentity(player)):\(String(describing: player.state)):\(player.originalURL?.lastPathComponent ?? player.currentURL?.lastPathComponent ?? "nil")"
        }
        return "poolSize=\(playerPool.count)/\(maxPoolSize), entries=[" + entries.joined(separator: ",") + "]"
    }

    public init(
        maxPoolSize: Int = PlayerKitConfiguration.default.playback.poolSize,
        preparationTimeout: TimeInterval = PlayerKitConfiguration.default.playback.preparationTimeout
    ) {
        precondition(maxPoolSize >= 1, "DYPlayerPool maxPoolSize must be >= 1")
        self.maxPoolSize = maxPoolSize
        self.preparationTimeout = preparationTimeout
        let initial = DYVideoPlayer(preparationTimeout: preparationTimeout)
        initial.isLooping = true
        currentPlayer = initial
        playerPool.append(initial)
    }

    /// 获取一个**与当前主播放器不同实例**的预加载槽位；若池已满且无法安全腾出槽位则新建实例返回（不会回收仍在使用的实例）。
    public func acquirePreloadPlayer() -> DYVideoPlayer? {
        if let idle = playerPool.first(where: {
            !isInUse($0) && ($0.state == .idle || $0.state == .finished || isErrorState($0.state))
        }) {
            idle.reset()
            markAsRecentlyUsed(idle)
            AppLog.player.info("PlayerPool acquire idle player=\(self.playerIdentity(idle), privacy: .public), snapshot=\(self.debugSnapshotDescription, privacy: .public)")
            return idle
        }

        if playerPool.count < maxPoolSize {
            let newPlayer = DYVideoPlayer(preparationTimeout: preparationTimeout)
            newPlayer.isLooping = true
            playerPool.append(newPlayer)
            AppLog.player.info("PlayerPool create preload player=\(self.playerIdentity(newPlayer), privacy: .public), snapshot=\(self.debugSnapshotDescription, privacy: .public)")
            return newPlayer
        }

        // 只考虑不在使用中的实例：预热中 / 最近播放缓存 / playerMap 里的实例被回收会造成同一实例被两个 index 引用
        let candidates = playerPool.filter { !isInUse($0) }

        if let pausedVictim = candidates.first(where: { $0.state == .paused }) {
            pausedVictim.stop()
            pausedVictim.reset()
            markAsRecentlyUsed(pausedVictim)
            AppLog.player.info("PlayerPool recycle paused player=\(self.playerIdentity(pausedVictim), privacy: .public), snapshot=\(self.debugSnapshotDescription, privacy: .public)")
            return pausedVictim
        }

        if let victim = candidates.first {
            victim.stop()
            victim.reset()
            markAsRecentlyUsed(victim)
            AppLog.player.info("PlayerPool recycle fallback player=\(self.playerIdentity(victim), privacy: .public), snapshot=\(self.debugSnapshotDescription, privacy: .public)")
            return victim
        }

        // 池已满且全部实例都在使用中：宁可超出 maxPoolSize 新建，也不回收在用实例
        let newPlayer = DYVideoPlayer(preparationTimeout: preparationTimeout)
        newPlayer.isLooping = true
        playerPool.append(newPlayer)
        AppLog.player.warning("PlayerPool all instances in use, create overflow player=\(self.playerIdentity(newPlayer), privacy: .public), snapshot=\(self.debugSnapshotDescription, privacy: .public)")
        return newPlayer
    }

    /// 将配置应用到池内所有播放器实例。
    public func applyConfigurationToAll(_ configuration: DYVideoPlayerConfiguration) {
        playerPool.forEach { $0.applyConfiguration(configuration) }
    }

    /// 将指定播放器提升为当前主播放器；若该实例不在池中则会先**收养**入池（必要时按 LRU 腾出名额）。
    public func promoteToCurrent(_ player: DYVideoPlayer) {
        ensurePooled(player)
        if player !== currentPlayer {
            currentPlayer = player
            markAsRecentlyUsed(player)
            AppLog.player.info("PlayerPool promote current player=\(self.playerIdentity(player), privacy: .public), snapshot=\(self.debugSnapshotDescription, privacy: .public)")
        }
    }

    private func ensurePooled(_ player: DYVideoPlayer) {
        guard !playerPool.contains(where: { $0 === player }) else { return }

        while playerPool.count >= maxPoolSize {
            guard let idx = playerPool.firstIndex(where: { $0 !== player && !isInUse($0) }) else {
                #if DEBUG
                assertionFailure("DYPlayerPool: pool at capacity and cannot evict; check maxPoolSize / ownership.")
                #endif
                break
            }
            let victim = playerPool.remove(at: idx)
            victim.stop()
            victim.reset()
        }

        if !playerPool.contains(where: { $0 === player }) {
            playerPool.append(player)
        }
    }

    /// 实例是否正在被上层使用（当前主播放器，或 `inUseProvider` 判定为在用）
    private func isInUse(_ player: DYVideoPlayer) -> Bool {
        if player === currentPlayer { return true }
        return inUseProvider?(player) == true
    }

    private func markAsRecentlyUsed(_ player: DYVideoPlayer) {
        if let index = playerPool.firstIndex(of: player) {
            playerPool.remove(at: index)
            playerPool.append(player)
        }
    }

    private func isErrorState(_ state: DYPlayerState) -> Bool {
        if case .error = state { return true }
        return false
    }

    private func playerIdentity(_ player: DYVideoPlayer) -> String {
        String(ObjectIdentifier(player).hashValue, radix: 16)
    }
}
