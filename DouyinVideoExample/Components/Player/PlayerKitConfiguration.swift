import Foundation

/// 播放器模块统一配置对象。
///
/// 设计目标：
/// 1. 把原先散落在各文件里的 `private let` 魔法值收敛到一处，启动时可整体替换；
/// 2. 只描述"值"，不持有任何运行时对象，便于从远端配置 / AB 实验 / 本地调试面板反序列化；
/// 3. 各模块通过**构造注入**读取自己关心的分组，不再直接读单例或写死常量。
///
/// 注入方式：`SceneDelegate` 在启动时构造一次并沿组合根（`AppCoordinator`）向下传递。
/// 未显式注入时使用 `.default`，与改造前的硬编码值完全一致（行为不变）。
public struct PlayerKitConfiguration: Equatable {

    // MARK: - Cache

    /// 缓存与本地代理相关配置。
    public struct Cache: Equatable {
        /// 缓存总容量上限（字节）
        public var maxBytes: Int64
        /// 下载超时（秒）
        public var downloadTimeout: TimeInterval
        /// 本地代理监听端口。
        ///
        /// 代理 URL 需要在同步接口里生成，因此端口必须固定（不能由系统分配）。
        /// 端口被占用时全链路降级为原始 URL 直连。
        public var proxyPort: UInt16

        public init(
            maxBytes: Int64 = 500 * 1024 * 1024,
            downloadTimeout: TimeInterval = 30,
            proxyPort: UInt16 = 8429
        ) {
            self.maxBytes = maxBytes
            self.downloadTimeout = downloadTimeout
            self.proxyPort = proxyPort
        }
    }

    // MARK: - Preload

    /// 预加载策略相关配置。
    public struct Preload: Equatable {
        /// 向后（下一屏）预加载条数
        public var nextCount: Int
        /// 向前（上一屏）预加载条数
        public var previousCount: Int
        /// 单条视频的字节级预加载窗口（字节）。
        ///
        /// 这是**唯一**的窗口来源：`VideoPreloadManager` 用它发起预加载，
        /// `VideoCacheManager.preload` 不再自带默认值，避免两处不一致。
        public var bytes: Int
        /// 并发预加载上限
        public var maxConcurrent: Int
        /// 策略更新防抖间隔（秒）
        public var debounce: TimeInterval

        public init(
            nextCount: Int = 1,
            previousCount: Int = 1,
            bytes: Int = 2 * 1024 * 1024,
            maxConcurrent: Int = 3,
            debounce: TimeInterval = 0.15
        ) {
            self.nextCount = nextCount
            self.previousCount = previousCount
            self.bytes = bytes
            self.maxConcurrent = maxConcurrent
            self.debounce = debounce
        }
    }

    // MARK: - Retry

    /// 播放失败重试与退避配置。
    public struct Retry: Equatable {
        /// 最大重试次数（含代理降级到直连的那一次）
        public var maxCount: Int
        /// 基础退避间隔（秒）
        public var baseBackoff: TimeInterval
        /// 退避倍数，实际间隔 = baseBackoff * multiplier^(retryCount-1)
        public var backoffMultiplier: Double

        public init(
            maxCount: Int = 2,
            baseBackoff: TimeInterval = 1.0,
            backoffMultiplier: Double = 2.0
        ) {
            self.maxCount = maxCount
            self.baseBackoff = baseBackoff
            self.backoffMultiplier = backoffMultiplier
        }
    }

    // MARK: - Playback

    /// 播放内核行为配置。
    public struct Playback: Equatable {
        /// 从调用 play 到进入可播放状态的最长等待时间（秒），超时进入 `.error`
        public var preparationTimeout: TimeInterval
        /// 对象池容量（含当前主播放器）
        public var poolSize: Int

        public init(
            preparationTimeout: TimeInterval = 12,
            poolSize: Int = 3
        ) {
            self.preparationTimeout = preparationTimeout
            self.poolSize = poolSize
        }
    }

    // MARK: - UI

    /// 交互侧参数。
    ///
    /// 本轮改造只做结构占位与常量登记，尚未接线（避免为纯 UI 参数改动多个控制器的构造链）。
    public struct UI: Equatable {
        /// 全屏控制层自动隐藏时长（秒）
        public var controlsAutoHide: TimeInterval
        /// 进度预览 seek 节流（秒）
        public var previewSeekThrottle: TimeInterval
        /// 全屏手势速度判定阈值（pt/s）
        public var gestureSpeedThreshold: CGFloat
        /// 全屏是否强制横屏（仅对横版视频生效：宽高比 > 1）。
        ///
        /// - `false`（默认，等同改造前行为）：跟随设备——竖着拿是竖屏全屏，横过来是横向全屏；
        /// - `true`：横版视频进全屏一律锁定横向，设备竖着拿也保持横屏。
        ///
        /// 强制横屏由 `PlayerOrientationGate` + 全屏页的 `supportedInterfaceOrientations`
        /// 共同约束为 `.landscape`；关闭时恢复为允许全部方向（不含倒置）。
        public var forceLandscapeFullscreen: Bool

        public init(
            controlsAutoHide: TimeInterval = 3.0,
            previewSeekThrottle: TimeInterval = 0.08,
            gestureSpeedThreshold: CGFloat = 40,
            forceLandscapeFullscreen: Bool = false
        ) {
            self.controlsAutoHide = controlsAutoHide
            self.previewSeekThrottle = previewSeekThrottle
            self.gestureSpeedThreshold = gestureSpeedThreshold
            self.forceLandscapeFullscreen = forceLandscapeFullscreen
        }
    }

    // MARK: - Composite

    public var cache: Cache
    public var preload: Preload
    public var retry: Retry
    public var playback: Playback
    public var ui: UI

    public init(
        cache: Cache = Cache(),
        preload: Preload = Preload(),
        retry: Retry = Retry(),
        playback: Playback = Playback(),
        ui: UI = UI()
    ) {
        self.cache = cache
        self.preload = preload
        self.retry = retry
        self.playback = playback
        self.ui = ui
    }

    /// 与改造前硬编码值完全一致的默认配置
    public static let `default` = PlayerKitConfiguration()
}

// MARK: - 全屏方向策略

public extension PlayerKitConfiguration.UI {
    /// 该视频进入全屏时是否强制横屏。
    ///
    /// 只有"开关打开 + 视频是横版（宽高比 > 1）"同时成立才强制；
    /// 竖版视频或宽高比未知时保持跟随设备，避免把竖版内容拉进横屏。
    /// - Parameter aspectRatio: 视频宽高比（宽 / 高）
    func shouldForceLandscape(aspectRatio: Double?) -> Bool {
        guard forceLandscapeFullscreen, let aspectRatio else { return false }
        return aspectRatio > 1
    }
}
