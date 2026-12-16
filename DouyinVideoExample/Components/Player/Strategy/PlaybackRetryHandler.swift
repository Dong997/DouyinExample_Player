/// @file PlaybackRetryHandler.swift
/// @brief 播放重试策略处理器 — 封装播放失败时的重试逻辑，支持最大重试次数和指数退避
/// @author jscn-app
/// @date 2025-05-14
import Foundation
import os.log

/// 播放失败时将 URL 加入缓存黑名单的能力（由 `VideoCacheManager` 实现，便于测试注入 mock）。
/// 标注 @MainActor 与 VideoCacheManager 的并发模型保持一致
@MainActor
public protocol VideoCacheBlacklisting: AnyObject {
    func addToBlacklist(url: URL)
    func removeFromBlacklist(url: URL)
    func clearAutoBlacklist()
}

public extension VideoCacheBlacklisting {
    /// 兼容只实现旧版黑名单能力的测试替身/外部实现。
    func removeFromBlacklist(url: URL) {}
    func clearAutoBlacklist() {}
}

extension VideoCacheManager: VideoCacheBlacklisting {}

/// 播放重试策略处理器
/// 负责封装播放失败时的重试逻辑 (Strategy Pattern)
/// 支持：
/// 1. 代理 URL 降级到原始 URL
/// 2. 原始 URL 重试（最大重试次数限制）
/// 3. 指数退避间隔，避免在 URL 永久失效时无限重试
///
/// 标注 @MainActor 因为持有 @MainActor 隔离的 cache 引用
@MainActor
public class PlaybackRetryHandler {

    /// 最大重试次数（含降级重试）
    public let maxRetryCount: Int

    /// 基础退避间隔（秒），实际间隔 = baseDelay * multiplier^(retryCount-1)
    public let baseBackoffDelay: TimeInterval

    /// 退避倍数（默认 2.0，来自 `PlayerKitConfiguration.Retry.backoffMultiplier`）
    public let backoffMultiplier: Double

    private let cache: VideoCacheBlacklisting

    /// 当前已重试次数
    private var retryCount: Int = 0

    /// 初始化重试策略处理器
    /// - Parameters:
    ///   - cache: 缓存黑名单服务
    ///   - maxRetryCount: 最大重试次数，默认 2
    ///   - baseBackoffDelay: 基础退避间隔（秒），默认 1.0
    ///   - backoffMultiplier: 退避倍数，默认 2.0
    public init(
        cache: VideoCacheBlacklisting,
        maxRetryCount: Int = 2,
        baseBackoffDelay: TimeInterval = 1.0,
        backoffMultiplier: Double = 2.0
    ) {
        self.cache = cache
        self.maxRetryCount = maxRetryCount
        self.baseBackoffDelay = baseBackoffDelay
        self.backoffMultiplier = backoffMultiplier
    }

    /// 检查是否需要重试，并返回重试策略
    /// - Parameters:
    ///   - error: 播放失败的错误
    ///   - currentURL: 当前播放失败的 URL
    ///   - originalURL: 视频原始 URL
    /// - Returns: 如果需要重试，返回重试使用的 URL；否则返回 nil
    public func shouldRetry(for error: Error?, currentURL: URL, originalURL: URL) -> URL? {
        guard retryCount < maxRetryCount else {
            AppLog.retry.warning("Max retry count (\(self.maxRetryCount, privacy: .public)) reached, giving up for: \(originalURL, privacy: .public)")
            reset()
            return nil
        }

        retryCount += 1
        let backoffDelay = baseBackoffDelay * pow(backoffMultiplier, Double(retryCount - 1))

        if currentURL != originalURL {
            AppLog.retry.warning("Retry \(self.retryCount, privacy: .public)/\(self.maxRetryCount, privacy: .public): Proxy URL failed, downgrading to original: \(originalURL, privacy: .public), backoff: \(backoffDelay, privacy: .public)s")
            cache.addToBlacklist(url: originalURL)
            return originalURL
        }

        AppLog.retry.info("Retry \(self.retryCount, privacy: .public)/\(self.maxRetryCount, privacy: .public): Retrying original URL: \(originalURL, privacy: .public), backoff: \(backoffDelay, privacy: .public)s")
        return originalURL
    }

    /// 计算当前重试的退避间隔
    /// - Returns: 退避等待时间（秒）
    public func currentBackoffDelay() -> TimeInterval {
        guard retryCount > 0 else { return 0 }
        return baseBackoffDelay * pow(backoffMultiplier, Double(retryCount - 1))
    }

    /// 重置重试计数（播放成功或切换视频时调用）
    public func reset() {
        retryCount = 0
    }

    /// 手动重试前清除该视频之前因代理/预加载失败留下的黑名单状态。
    /// 黑名单只用于隔离一次失败的缓存路径，不能阻止用户在网络恢复后重新请求资源。
    public func reset(for originalURL: URL) {
        reset()
        cache.removeFromBlacklist(url: originalURL)
        AppLog.retry.info("Cleared retry blacklist for: \(originalURL.lastPathComponent, privacy: .public)")
    }

    /// 网络恢复后清除由预加载失败产生的临时黑名单。
    public func clearTransientBlacklists() {
        cache.clearAutoBlacklist()
        AppLog.retry.info("Cleared transient preload blacklists after network recovery")
    }
}
