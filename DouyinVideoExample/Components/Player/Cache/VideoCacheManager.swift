import Foundation
import HTTPMediaCache
import os.log

/// 视频缓存管理器的预加载回调协议
/// 提供预加载进度、完成与失败三类事件
public protocol VideoCacheManagerDelegate: AnyObject {
    /// 预加载进度变更回调
    /// - Parameters:
    ///   - manager: 缓存管理器实例
    ///   - progress: 当前预加载进度 (0.0 ~ 1.0)
    ///   - url: 正在预加载的资源 URL
    func videoCacheManager(_ manager: VideoCacheManager, didUpdatePreloadProgress progress: Double, for url: URL)

    /// 单个资源预加载完成回调
    /// - Parameters:
    ///   - manager: 缓存管理器实例
    ///   - url: 预加载完成的资源 URL
    func videoCacheManager(_ manager: VideoCacheManager, didFinishPreloadFor url: URL)

    /// 单个资源预加载失败回调
    /// - Parameters:
    ///   - manager: 缓存管理器实例
    ///   - url: 预加载失败的资源 URL
    ///   - error: 具体错误信息
    func videoCacheManager(_ manager: VideoCacheManager, didFailPreloadFor url: URL, error: Error)
}

public extension VideoCacheManagerDelegate {
    func videoCacheManager(_ manager: VideoCacheManager, didUpdatePreloadProgress progress: Double, for url: URL) {}
    func videoCacheManager(_ manager: VideoCacheManager, didFinishPreloadFor url: URL) {}
    func videoCacheManager(_ manager: VideoCacheManager, didFailPreloadFor url: URL, error: Error) {}
}

public extension Notification.Name {
    /// 预加载进度通知，userInfo: ["url": URL, "progress": Double]
    static let videoCacheManagerPreloadProgress = Notification.Name("VideoCacheManagerPreloadProgress")
    /// 预加载完成通知，userInfo: ["url": URL]
    static let videoCacheManagerPreloadFinished = Notification.Name("VideoCacheManagerPreloadFinished")
    /// 预加载失败通知，userInfo: ["url": URL, "error": Error]
    static let videoCacheManagerPreloadFailed = Notification.Name("VideoCacheManagerPreloadFailed")
}

/// 视频缓存管理器 - 基于 HTTPMediaCache 封装
/// 负责视频资源的缓存、预加载、代理 URL 生成等
///
/// 与 KTVHTTPCache 的对应关系：
/// - `proxyIsRunning` / `proxyStart` → `HTTPMediaCache.isRunning` / `HTTPMediaCache.start(port:)`
/// - `proxyURL(withOriginalURL:)` → `HTTPMediaCache.proxyURL(for:)`（同步场景用同库的 `ProxyURLCodec`）
/// - `cacheTotalCacheLength` / `cacheDelete*` / `cacheCompleteFileURL` / `cacheCacheItem` → `totalCacheLength` / `deleteCache(s)` / `completeFileURL` / `cacheItem`
/// - `KTVHCDataLoader` + `KTVHCDataLoaderDelegate` → `PreloadTask`（`progress` 异步序列 + `waitForCompletion()` + `cancel()`）
/// - `downloadSet*` 系列 → `setDownload*` 系列
///
/// 线程安全策略：
/// 所有可变状态（黑名单、预加载任务）均通过 @MainActor 保护，
/// 移除了原有的 stateQueue，避免 sync 调用可能导致的死锁风险。
/// HTTPMediaCache 的预加载进度回调可能来自后台线程，统一回到主线程处理。
/// 业务层（首页控制器、播放编排服务）只依赖这个协议，不依赖具体缓存实现。
///
/// 只暴露业务真正需要的三件事：启动本地代理、清空缓存、把原始 URL 换成代理 URL。
/// 预加载、黑名单、缓存查询等能力仍留在 `VideoCacheManager` 上，
/// 由同层的 `VideoPreloadManager` / `PlaybackRetryHandler` 按需使用。
@MainActor
public protocol VideoCaching: AnyObject {
    /// 启动本地代理；返回是否已就绪（失败时播放链路自动降级为直连）
    @discardableResult
    func start() async -> Bool
    /// 清空全部缓存
    func clearAllCache() async
    /// 原始 URL → 本地代理 URL（代理不可用时原样返回）
    func getProxyURL(for originalURL: URL) -> URL
}

/// 缓存与本地代理管理。
@MainActor
public class VideoCacheManager: NSObject, VideoCaching {

    /// 全局单例访问入口（保留给未走组合根的调用点；业务层应通过构造注入使用 `VideoCaching`）
    public static let shared = VideoCacheManager()

    /// 播放器模块统一配置（缓存容量、下载超时、代理端口）
    private let configuration: PlayerKitConfiguration

    /// 本地代理监听端口
    ///
    /// 代理 URL 需要在同步接口里生成（与 KTVHTTPCache 时期一致），
    /// 因此这里使用固定端口而不是由系统分配：`ProxyURLCodec` 用同一个端口即可同步拼出代理 URL。
    /// 端口被占用导致启动失败时，全链路降级为原始 URL 直连。
    private var proxyPort: UInt16 { configuration.cache.proxyPort }

    /// 预加载任务状态，key 为 URL 字符串
    private enum PreloadState {
        /// 已提交但尚未拿到 PreloadTask 句柄
        case starting
        /// 已开始执行，持有可取消的句柄
        case running(PreloadTask)
    }

    private var preloads: [String: PreloadState] = [:]

    /// 代理 URL 编解码器，端口取自配置
    private let proxyURLCodec: ProxyURLCodec

    /// 代理是否已成功启动（`getProxyURL` 为同步接口，需要同步可读的状态）
    private var isProxyRunning = false
    /// 进行中的代理启动任务：所有调用方共享同一次启动，避免并发重复 bind
    private var proxyStartTask: Task<Bool, Never>?

    /// 手动加入的黑名单 URL 集合（业务层通过 addToBlacklist 管理）
    private var manualBlacklistedURLs: Set<URL> = []
    /// 自动记录的黑名单 URL 集合（由预加载失败自动维护）
    private var autoBlacklistedURLs: Set<URL> = []
    /// 自动黑名单的时间戳，用于计算 TTL 是否过期
    private var autoBlacklistTimestamps: [URL: Date] = [:]

    /// 是否启用自动黑名单逻辑，默认 true
    public var isAutoBlacklistEnabled: Bool = true
    /// 自动黑名单有效期，nil 表示永久有效
    public var autoBlacklistTTL: TimeInterval?

    /// 外部 delegate，用于接收预加载进度和结果回调
    public weak var delegate: VideoCacheManagerDelegate?

    /// - Parameter configuration: 播放器模块统一配置（缓存容量 / 下载超时 / 代理端口）
    public init(configuration: PlayerKitConfiguration = .default) {
        self.configuration = configuration
        self.proxyURLCodec = ProxyURLCodec(port: configuration.cache.proxyPort)
        super.init()
        bootstrap()
    }

    // MARK: - Blacklist Management

    /// 手动将 URL 加入黑名单 (通常用于播放器报错时)
    public func addToBlacklist(url: URL) {
        manualBlacklistedURLs.insert(url)
        AppLog.cache.info("URL added to blacklist manually: \(url.lastPathComponent, privacy: .public)")
    }

    /// 清除指定 URL 的手动/自动黑名单状态，允许下一次播放重新选择缓存代理。
    public func removeFromBlacklist(url: URL) {
        manualBlacklistedURLs.remove(url)
        autoBlacklistedURLs.remove(url)
        autoBlacklistTimestamps.removeValue(forKey: url)
        AppLog.cache.info("URL removed from blacklist: \(url.lastPathComponent, privacy: .public)")
    }

    /// 清除网络异常期间产生的预加载临时黑名单。
    /// 手动黑名单不在这里清理，避免覆盖代理失败后的明确降级策略。
    public func clearAutoBlacklist() {
        guard !autoBlacklistedURLs.isEmpty else { return }
        let count = autoBlacklistedURLs.count
        autoBlacklistedURLs.removeAll()
        autoBlacklistTimestamps.removeAll()
        AppLog.cache.info("Cleared auto preload blacklist count=\(count, privacy: .public)")
    }

    /// 检查 URL 是否在黑名单中（含手动和自动黑名单，支持 TTL 过期清理）
    /// - Parameter url: 待检查的 URL
    /// - Returns: 是否在黑名单中
    private func isURLInBlacklist(_ url: URL) -> Bool {
        if manualBlacklistedURLs.contains(url) {
            return true
        }
        if !isAutoBlacklistEnabled {
            return false
        }
        if let ttl = autoBlacklistTTL {
            if let createdAt = autoBlacklistTimestamps[url] {
                let interval = Date().timeIntervalSince(createdAt)
                if interval > ttl {
                    autoBlacklistedURLs.remove(url)
                    autoBlacklistTimestamps.removeValue(forKey: url)
                    return false
                }
            } else if autoBlacklistedURLs.contains(url) {
                autoBlacklistTimestamps[url] = Date()
            }
        }
        return autoBlacklistedURLs.contains(url)
    }

    // MARK: - Configuration

    /// 应用配置并启动代理
    /// HTTPMediaCache 的配置与启动接口均为 async，这里在单例初始化后异步完成，
    /// 保证首次播放前代理已经就绪。
    private func bootstrap() {
        Task { [weak self] in
            guard let self else { return }
            await self.applyConfiguration()
            _ = await self.start()
        }
    }

    /// 初始化配置（取值全部来自 `PlayerKitConfiguration.Cache`）
    private func applyConfiguration() async {
        await HTTPMediaCache.setMaxCacheLength(configuration.cache.maxBytes)
        await HTTPMediaCache.setDownloadTimeoutInterval(configuration.cache.downloadTimeout)

        // 与 KTVHTTPCache 时期保持一致的白名单内容类型。
        // HTTPMediaCache 使用包含匹配（case-insensitive substring），与 KTVHTTPCache 的 containsString 语义一致。
        let contentTypes = [
            "video/mp4",
            "video/mpeg",
            "video/quicktime",
            "video/x-m4v",
            "video/x-flv",
            "video/x-msvideo",
            "audio/mpeg",
            "audio/x-wav",
            "application/octet-stream",
            "binary/octet-stream",
            "application/x-www-form-urlencoded"
        ]
        await HTTPMediaCache.setDownloadAcceptableContentTypes(contentTypes)

        // 返回 true 表示「继续加载」，与 KTVHTTPCache 的 unacceptableContentTypeDisposer 语义一致
        await HTTPMediaCache.setDownloadUnacceptableContentTypeDisposer { url, contentType in
            AppLog.cache.warning("Unacceptable Content-Type: \(contentType, privacy: .public) for URL: \(url.lastPathComponent, privacy: .public)")
            return true
        }
    }

    /// 启动本地代理服务
    ///
    /// 并发约束：`HTTPMediaCache.start(port:)` 内部的 `NIOProxyServer` 在 `bind` 期间会让出 actor，
    /// 并发调用可能重复 bind（后一次 EADDRINUSE）并把已成功启动的 channel/codec 回滚成 stopped，
    /// 因此这里用单一 Task 串行化启动，所有调用方共享同一次结果。
    @discardableResult
    public func start() async -> Bool {
        if isProxyRunning, await HTTPMediaCache.isRunning {
            return true
        }
        if let inFlight = proxyStartTask {
            return await inFlight.value
        }

        let task = Task { [weak self] () -> Bool in
            guard let self else { return false }
            if await HTTPMediaCache.isRunning {
                self.isProxyRunning = true
                return true
            }
            do {
                try await HTTPMediaCache.start(port: self.proxyPort)
                self.isProxyRunning = true
                AppLog.cache.info("Proxy started successfully on port \(self.proxyPort, privacy: .public)")
                return true
            } catch {
                self.isProxyRunning = false
                AppLog.cache.error("Proxy start failed: \(String(describing: error), privacy: .public)")
                return false
            }
        }
        proxyStartTask = task
        let result = await task.value
        proxyStartTask = nil
        return result
    }

    /// 同步入口的补齐启动：代理未就绪时异步拉起，本次调用降级为原始 URL
    private func startIfNeeded() {
        guard !isProxyRunning else { return }
        Task { [weak self] in
            _ = await self?.start()
        }
    }

    // MARK: - URL Handling

    /// 获取代理 URL
    /// - Parameter originalURL: 原始视频 URL
    /// - Returns: 代理后的 URL，如果生成失败返回原始 URL
    public func getProxyURL(for originalURL: URL) -> URL {
        if isURLInBlacklist(originalURL) {
            AppLog.cache.info("URL is in blacklist, using original URL: \(originalURL.lastPathComponent, privacy: .public)")
            return originalURL
        }

        guard isProxyRunning else {
            startIfNeeded()
            AppLog.cache.warning("Proxy unavailable, using original URL: \(originalURL.lastPathComponent, privacy: .public)")
            return originalURL
        }

        do {
            let proxyURL = try proxyURLCodec.proxyURL(for: originalURL, bindToLocalhost: true)
            AppLog.cache.info("Proxy URL resolved original=\(originalURL.absoluteString, privacy: .public), proxy=\(proxyURL.absoluteString, privacy: .public)")
            return proxyURL
        } catch {
            AppLog.cache.warning("Proxy URL generation failed, using original URL: \(originalURL.lastPathComponent, privacy: .public), error: \(String(describing: error), privacy: .public)")
            return originalURL
        }
    }

    // MARK: - Cache Management

    /// 获取当前缓存总大小 (字节)
    public func calculateCacheSize() async -> Int64 {
        do {
            return try await HTTPMediaCache.totalCacheLength()
        } catch {
            AppLog.cache.error("Read total cache length failed: \(String(describing: error), privacy: .public)")
            return 0
        }
    }

    /// 清除所有缓存
    public func clearAllCache() async {
        cancelAllPreloads()
        do {
            try await HTTPMediaCache.deleteAllCaches()
            AppLog.cache.info("All caches deleted")
        } catch {
            AppLog.cache.error("Delete all caches failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// 删除指定 URL 的缓存
    public func clearCache(for url: URL) async {
        do {
            try await HTTPMediaCache.deleteCache(for: url)
        } catch {
            AppLog.cache.error("Delete cache failed: \(url.lastPathComponent, privacy: .public), error: \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: - Cache Status

    /// 判断是否已完全缓存
    public func isFullyCached(for url: URL) async -> Bool {
        return await getCacheFileURL(for: url) != nil
    }

    /// 获取缓存的本地文件路径 (仅当完全缓存时可用)
    public func getCacheFileURL(for url: URL) async -> URL? {
        do {
            return try await HTTPMediaCache.completeFileURL(for: url)
        } catch {
            AppLog.cache.error("Read complete file URL failed: \(url.lastPathComponent, privacy: .public), error: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// 获取缓存状态 (已缓存大小, 总大小)
    public func getCacheState(for url: URL) async -> (cached: Int64, total: Int64) {
        do {
            guard let item = try await HTTPMediaCache.cacheItem(for: url) else {
                return (0, 0)
            }
            return (item.cachedLength, item.totalLength)
        } catch {
            AppLog.cache.error("Read cache item failed: \(url.lastPathComponent, privacy: .public), error: \(String(describing: error), privacy: .public)")
            return (0, 0)
        }
    }

    /// 判断是否已缓存足够的预加载数据
    /// - Parameters:
    ///   - url: 视频 URL
    ///   - length: 期望已缓存的最小字节数
    /// - Returns: 是否已满足预加载字节要求
    public func hasCachedData(for url: URL, minimumLength length: Int) async -> Bool {
        guard length > 0 else { return true }
        let cacheState = await getCacheState(for: url)
        return cacheState.cached >= Int64(length)
    }

    // MARK: - Preloading

    /// 预加载视频
    /// - Parameters:
    ///   - url: 视频 URL
    ///   - length: 预加载长度（字节）。**必须由调用方传入**，唯一来源是
    ///     `PlayerKitConfiguration.Preload.bytes`，避免这里再留一份默认值与预加载策略不一致。
    @discardableResult
    public func preload(url: URL, length: Int) -> Bool {
        if isURLInBlacklist(url) {
            AppLog.cache.debug("URL is in blacklist, skip preloading: \(url.lastPathComponent, privacy: .public)")
            return false
        }

        guard isProxyRunning else {
            startIfNeeded()
            AppLog.cache.warning("Proxy unavailable, skip preloading: \(url.lastPathComponent, privacy: .public)")
            return false
        }

        let urlString = url.absoluteString
        guard preloads[urlString] == nil else {
            AppLog.cache.debug("Preload already running: \(url.lastPathComponent, privacy: .public), loaders=\(self.preloads.count, privacy: .public)")
            return true
        }

        startPreload(for: url, length: length)
        AppLog.cache.info("Start preloading: \(url.lastPathComponent, privacy: .public), range=bytes=0-\(length - 1, privacy: .public), activeLoaders=\(self.preloads.count, privacy: .public)")
        return true
    }

    /// 发起字节级预加载
    ///
    /// 对应 KTVHTTPCache 时期 `KTVHCDataRequest(headers: ["Range": "bytes=0-(length-1)"])` + `KTVHCDataLoader` 的组合：
    /// HTTPMediaCache 用 `PreloadOptions.fileLimit = .byteCount` 表达同样的「前缀字节窗口」，
    /// 用 `PreloadTask.progress` 承接进度回调，用 `waitForCompletion()` 承接完成/失败回调。
    private func startPreload(for url: URL, length: Int) {
        let urlString = url.absoluteString
        preloads[urlString] = .starting

        // 默认 Range 为 bytes=0-，实际窗口由 fileLimit 控制
        let request = CacheRequest(url: url)
        let options = PreloadOptions(
            hlsLimit: .byteCount(Int64(length)),
            fileLimit: .byteCount(Int64(length))
        )

        Task { [weak self] in
            guard let self else { return }
            do {
                let task = try await HTTPMediaCache.preload(request, options: options)
                guard self.preloads[urlString] != nil else {
                    // 提交过程中已被取消
                    task.cancel()
                    return
                }
                self.preloads[urlString] = .running(task)
                self.observeProgress(of: task, for: url)
                try await task.waitForCompletion()
                self.finishPreload(for: url, error: nil)
            } catch is CancellationError {
                _ = self.preloads.removeValue(forKey: urlString)
                AppLog.cache.debug("Preload cancelled: \(url.lastPathComponent, privacy: .public)")
            } catch {
                self.finishPreload(for: url, error: error)
            }
        }
    }

    /// 消费预加载进度流（对应 KTVHCDataLoaderDelegate 的 didChangeProgress）
    private func observeProgress(of task: PreloadTask, for url: URL) {
        Task { [weak self] in
            for await progress in task.progress {
                guard let self else { return }
                self.delegate?.videoCacheManager(self, didUpdatePreloadProgress: progress, for: url)
                let userInfo: [AnyHashable: Any] = ["url": url, "progress": progress]
                NotificationCenter.default.post(name: .videoCacheManagerPreloadProgress, object: self, userInfo: userInfo)
            }
        }
    }

    /// 预加载结束（成功或失败）的统一收尾
    private func finishPreload(for url: URL, error: Error?) {
        _ = preloads.removeValue(forKey: url.absoluteString)

        if let error {
            AppLog.cache.error("Preload failed: \(url.lastPathComponent, privacy: .public), error: \(error.localizedDescription, privacy: .public)")
            if isAutoBlacklistEnabled {
                autoBlacklistedURLs.insert(url)
                autoBlacklistTimestamps[url] = Date()
            }
            delegate?.videoCacheManager(self, didFailPreloadFor: url, error: error)
            let userInfo: [AnyHashable: Any] = ["url": url, "error": error]
            NotificationCenter.default.post(name: .videoCacheManagerPreloadFailed, object: self, userInfo: userInfo)
        } else {
            AppLog.cache.info("Preload finished: \(url.lastPathComponent, privacy: .public)")
            delegate?.videoCacheManager(self, didFinishPreloadFor: url)
            let userInfo: [AnyHashable: Any] = ["url": url]
            NotificationCenter.default.post(name: .videoCacheManagerPreloadFinished, object: self, userInfo: userInfo)
        }
    }

    /// 取消预加载
    public func cancelPreload(for url: URL) {
        let urlString = url.absoluteString
        guard let state = preloads.removeValue(forKey: urlString) else { return }
        if case let .running(task) = state {
            task.cancel()
        }
        AppLog.cache.debug("Cancel preloading: \(url.lastPathComponent, privacy: .public)")
    }

    /// 取消所有预加载
    public func cancelAllPreloads() {
        let count = preloads.count
        for state in preloads.values {
            if case let .running(task) = state {
                task.cancel()
            }
        }
        if count > 0 {
            AppLog.cache.info("Cancel all preloads: count=\(count, privacy: .public)")
        }
        preloads.removeAll()
    }
}
