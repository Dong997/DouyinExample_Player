import Foundation
import UIKit

/// 播放器事件订阅句柄。
///
/// 用法：`let token = player.multicastDelegate.subscribe(self)`，持有方保存 token；
/// token 释放（持有方销毁、或主动置 nil / `cancel()`）即自动从多播注销，
/// 从根上消除「漏一次 remove 导致事件打到已销毁页面」的问题。
/// 幂等：重复 `subscribe` 不会重复注册（底层 `add` 本身幂等），`cancel` 可重复调用。
public final class DYVideoPlayerSubscription {

    private weak var center: DYVideoPlayerMulticastDelegate?
    private weak var subscriber: DYVideoPlayerDelegate?
    private var isCancelled = false

    init(center: DYVideoPlayerMulticastDelegate, subscriber: DYVideoPlayerDelegate) {
        self.center = center
        self.subscriber = subscriber
    }

    /// 主动注销（幂等）
    public func cancel() {
        guard !isCancelled else { return }
        isCancelled = true
        if let subscriber = subscriber {
            center?.remove(subscriber)
        }
        center = nil
        subscriber = nil
    }

    deinit {
        cancel()
    }
}

/// 播放器多播委托中心
/// 替代单一 delegate 模式，允许多个订阅者同时接收播放器事件
/// 订阅者以弱引用持有，不会造成循环引用
/// 线程安全：所有操作在主线程执行
public class DYVideoPlayerMulticastDelegate: DYVideoPlayerDelegate {

    /// 弱引用订阅者包装，避免循环引用
    private class WeakWrapper {
        weak var subscriber: AnyObject?
        init(_ subscriber: AnyObject) {
            self.subscriber = subscriber
        }
    }

    /// 订阅者列表（有序，先添加的先收到回调）
    private var wrappers: [WeakWrapper] = []

    public init() {}

    // MARK: - Subscribe / Unsubscribe

    /// 订阅事件并返回句柄（推荐入口）。
    ///
    /// 句柄释放即自动注销，调用方无需再手写 `remove`；重复订阅同一订阅者不会重复注册。
    /// - Parameter subscriber: 遵循 DYVideoPlayerDelegate 的订阅者
    /// - Returns: 订阅句柄，持有期间有效
    @discardableResult
    public func subscribe(_ subscriber: DYVideoPlayerDelegate) -> DYVideoPlayerSubscription {
        add(subscriber)
        return DYVideoPlayerSubscription(center: self, subscriber: subscriber)
    }

    /// 添加订阅者
    /// 如果该订阅者已存在，不会重复添加
    /// - Parameter subscriber: 遵循 DYVideoPlayerDelegate 的订阅者
    public func add(_ subscriber: DYVideoPlayerDelegate) {
        purgeDeallocated()
        guard !contains(subscriber) else { return }
        wrappers.append(WeakWrapper(subscriber))
    }

    /// 移除订阅者
    /// - Parameter subscriber: 要移除的订阅者
    public func remove(_ subscriber: DYVideoPlayerDelegate) {
        wrappers.removeAll { $0.subscriber === subscriber }
    }

    /// 移除所有订阅者
    public func removeAll() {
        wrappers.removeAll()
    }

    // MARK: - DYVideoPlayerDelegate

    public func player(_ player: DYVideoPlayerSession, didChangeState state: DYPlayerState) {
        forEach { $0.player(player, didChangeState: state) }
    }

    public func player(_ player: DYVideoPlayerSession, didUpdateProgress progress: Double, currentTime: Double, totalTime: Double) {
        forEach { $0.player(player, didUpdateProgress: progress, currentTime: currentTime, totalTime: totalTime) }
    }

    public func player(_ player: DYVideoPlayerSession, didUpdateBuffer progress: Double) {
        forEach { $0.player(player, didUpdateBuffer: progress) }
    }

    public func player(_ player: DYVideoPlayerSession, didFailWithError error: Error?) {
        forEach { $0.player(player, didFailWithError: error) }
    }

    public func playerDidFinishPlaying(_ player: DYVideoPlayerSession) {
        forEach { $0.playerDidFinishPlaying(player) }
    }

    public func player(_ player: DYVideoPlayerSession, didUpdateVideoSize size: CGSize) {
        forEach { $0.player(player, didUpdateVideoSize: size) }
    }

    public func player(_ player: DYVideoPlayerSession, didChangeContainerFrom oldContainer: UIView?, to newContainer: UIView?) {
        forEach { $0.player(player, didChangeContainerFrom: oldContainer, to: newContainer) }
    }

    // MARK: - Private

    /// 遍历所有存活的订阅者并执行闭包
    private func forEach(_ body: (DYVideoPlayerDelegate) -> Void) {
        purgeDeallocated()
        for wrapper in wrappers {
            if let subscriber = wrapper.subscriber as? DYVideoPlayerDelegate {
                body(subscriber)
            }
        }
    }

    /// 检查是否已包含指定订阅者
    private func contains(_ subscriber: AnyObject) -> Bool {
        return wrappers.contains { $0.subscriber === subscriber }
    }

    /// 清理已被释放的弱引用包装
    private func purgeDeallocated() {
        wrappers.removeAll { $0.subscriber == nil }
    }
}
