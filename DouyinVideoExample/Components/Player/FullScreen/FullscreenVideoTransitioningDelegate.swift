import UIKit

/// 全屏视频转场代理，负责提供自定义 Present 和 Dismiss 动画控制器
final class FullscreenVideoTransitioningDelegate: NSObject, UIViewControllerTransitioningDelegate {
    /// 原始视频容器视图，用于计算转场起始与结束位置
    private weak var originView: UIView?
    /// 进入全屏时支持的屏幕方向掩码，用于确定旋转方向
    private let fullscreenOrientationMask: UIInterfaceOrientationMask
    /// 是否使用简化转场（淡入淡出），用于进全屏会伴随转屏的场景。
    ///
    /// 强制横屏时，present 动画开始时窗口还是竖屏，而全屏页最终是横向：
    /// 此时"从 cell 放大"的快照是按竖屏几何算的，旋转后必然错位，
    /// 因此改用淡入/淡出，不做快照飞行。
    private let prefersSimpleTransition: Bool

    /// 使用原始容器视图及全屏方向配置初始化转场代理
    /// - Parameters:
    ///   - originView: 原始小窗视频所在视图，用于生成转场快照
    ///   - fullscreenOrientationMask: 目标全屏方向配置
    ///   - prefersSimpleTransition: 是否跳过快照飞行，改用淡入淡出（进全屏会转屏时为 true）
    init(
        originView: UIView,
        fullscreenOrientationMask: UIInterfaceOrientationMask,
        prefersSimpleTransition: Bool = false
    ) {
        self.originView = originView
        self.fullscreenOrientationMask = fullscreenOrientationMask
        self.prefersSimpleTransition = prefersSimpleTransition
        super.init()
    }
    
    /// 提供自定义 Present 动画控制器
    /// - Parameters:
    ///   - presented: 将要呈现的控制器
    ///   - presenting: 触发展示的控制器
    ///   - source: 源控制器
    /// - Returns: 实现全屏进入动画的动画控制器
    func animationController(forPresented presented: UIViewController, presenting: UIViewController, source: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        return FullscreenVideoPresentAnimator(
            originView: originView,
            fullscreenOrientationMask: fullscreenOrientationMask,
            prefersSimpleTransition: prefersSimpleTransition
        )
    }
    
    /// 提供自定义 Dismiss 动画控制器
    /// - Parameter dismissed: 即将被关闭的全屏控制器
    /// - Returns: 实现全屏退出动画的动画控制器
    func animationController(forDismissed dismissed: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        return FullscreenVideoDismissAnimator(
            originView: originView,
            fullscreenOrientationMask: fullscreenOrientationMask
        )
    }
}

/// 全屏视频进入动画控制器（小窗 → 全屏）
final class FullscreenVideoPresentAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    /// 原始视频容器视图，用于确定小窗位置及生成快照
    private weak var originView: UIView?
    /// 全屏方向掩码，用于确定是否需要横屏旋转
    private let fullscreenOrientationMask: UIInterfaceOrientationMask
    /// 是否跳过快照飞行，改用淡入（进全屏会转屏时为 true）
    private let prefersSimpleTransition: Bool
    /// 转场动画时长
    private let animationDuration: TimeInterval = 0.28
    
    /// 初始化进入动画控制器
    /// - Parameters:
    ///   - originView: 原始小窗视频视图
    ///   - fullscreenOrientationMask: 目标全屏方向配置
    ///   - prefersSimpleTransition: 是否跳过快照飞行
    init(
        originView: UIView?,
        fullscreenOrientationMask: UIInterfaceOrientationMask,
        prefersSimpleTransition: Bool = false
    ) {
        self.originView = originView
        self.fullscreenOrientationMask = fullscreenOrientationMask
        self.prefersSimpleTransition = prefersSimpleTransition
        super.init()
    }
    
    /// 返回转场动画时长
    func transitionDuration(using transitionContext: UIViewControllerContextTransitioning?) -> TimeInterval {
        return animationDuration
    }
    
    /// 执行动画：从小窗位置放大到全屏。
    ///
    /// 与退出对称：直接对**真实的全屏视图**做形变，不再用 `snapshotView`。
    /// AVPlayerLayer 的画面是独立合成层，视图快照拍不到视频内容，快照只会是一块黑
    /// （参考项目 AlloyPlayer 的 `FullscreenCoordinator` 也是"真实视图 + frame 动画"，
    /// 全程没有任何快照）。
    func animateTransition(using transitionContext: UIViewControllerContextTransitioning) {
        guard
            let containerView = transitionContext.containerView as UIView?,
            let toView = transitionContext.view(forKey: .to)
        else {
            transitionContext.completeTransition(false)
            return
        }

        let dimmingView = UIView(frame: containerView.bounds)
        dimmingView.backgroundColor = .black
        dimmingView.alpha = 0

        /// 全屏目标视图填满容器
        toView.frame = containerView.bounds
        // 强制横屏时进全屏会伴随一次转屏，转场容器尺寸会在动画中途变化；
        // 用 autoresizing 让目标视图跟着容器走，避免残留一块旧尺寸的黑边。
        toView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        toView.alpha = 1

        containerView.addSubview(dimmingView)
        containerView.addSubview(toView)

        // 起点形变：默认只做轻微放大；原 cell 仍可见时从小窗位置开始放大
        var startTransform = CGAffineTransform(scaleX: 0.985, y: 0.985)
        if !prefersSimpleTransition, let originView, originView.window != nil {
            let bounds = containerView.bounds
            let sourceRect = originView.convert(originView.bounds, to: containerView)
            let scaleX = bounds.width > 0 ? sourceRect.width / bounds.width : 1
            let scaleY = bounds.height > 0 ? sourceRect.height / bounds.height : 1
            startTransform = CGAffineTransform(scaleX: scaleX, y: scaleY)
                .concatenating(
                    CGAffineTransform(
                        translationX: sourceRect.midX - bounds.midX,
                        y: sourceRect.midY - bounds.midY
                    )
                )
            toView.layer.cornerRadius = 12
            toView.layer.cornerCurve = .continuous
            toView.layer.masksToBounds = true
        }
        toView.transform = startTransform

        UIView.animate(
            withDuration: animationDuration,
            delay: 0,
            options: [.curveEaseOut, .beginFromCurrentState]
        ) {
            dimmingView.alpha = 0.55
            toView.transform = .identity
        } completion: { finished in
            dimmingView.removeFromSuperview()
            toView.transform = .identity
            toView.layer.cornerRadius = 0
            toView.layer.masksToBounds = false
            toView.alpha = 1
            transitionContext.completeTransition(finished && !transitionContext.transitionWasCancelled)
        }
    }
}

/// 全屏视频退出动画控制器（全屏 → 小窗或淡出）
final class FullscreenVideoDismissAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    /// 原始视频容器视图，用于计算回到小窗时的目标位置
    private weak var originView: UIView?
    /// 全屏方向掩码，用于确定横竖屏退出策略
    private let fullscreenOrientationMask: UIInterfaceOrientationMask
    /// 转场动画时长
    private let animationDuration: TimeInterval = 0.24
    
    /// 初始化退出动画控制器
    /// - Parameters:
    ///   - originView: 原始小窗视频视图
    ///   - fullscreenOrientationMask: 当前全屏方向配置
    init(
        originView: UIView?,
        fullscreenOrientationMask: UIInterfaceOrientationMask
    ) {
        self.originView = originView
        self.fullscreenOrientationMask = fullscreenOrientationMask
        super.init()
    }
    
    /// 返回转场动画时长
    func transitionDuration(using transitionContext: UIViewControllerContextTransitioning?) -> TimeInterval {
        return animationDuration
    }
    
    /// 执行退出动画：
    /// - 原 cell 仍可见：把真实的全屏视图形变到该 cell 的当前位置（画面全程可见，不出现黑帧）
    /// - 原 cell 已回收/不可见：退化为淡出缩放
    func animateTransition(using transitionContext: UIViewControllerContextTransitioning) {
        guard
            let containerView = transitionContext.containerView as UIView?,
            let fromView = transitionContext.view(forKey: .from),
            let toView = transitionContext.view(forKey: .to)
        else {
            transitionContext.completeTransition(false)
            return
        }
        
        toView.frame = containerView.bounds
        toView.alpha = 1

        let dimmingView = UIView(frame: containerView.bounds)
        dimmingView.backgroundColor = .black
        dimmingView.alpha = 1

        containerView.insertSubview(toView, belowSubview: fromView)
        containerView.insertSubview(dimmingView, belowSubview: fromView)

        // 回到原位置的路径：直接对 fromView 做形变，让它缩到原 cell 当前 frame。
        //
        // 这里**不能**再用 `snapshotView(afterScreenUpdates:)` 做飞回快照：
        // AVPlayerLayer 的画面是独立合成层，不会被视图快照捕获，
        // 快照里只剩黑色背景 + 控制层，而快照出现的同时 `fromView.isHidden` 又把真实画面藏了起来，
        // 于是"缩回小窗"的这 0.24s 实际上是一整块黑矩形 —— 就是用户看到的"黑一下再消失"。
        // 改为对真实视图做 transform：视频层全程可见，且 transform 不触发 Auto Layout，内部布局不会跳。
        if let originView, originView.window != nil {
            let targetFrame = originView.convert(originView.bounds, to: containerView)
            let sourceFrame = fromView.frame
            let scaleX = sourceFrame.width > 0 ? targetFrame.width / sourceFrame.width : 1
            let scaleY = sourceFrame.height > 0 ? targetFrame.height / sourceFrame.height : 1
            let dx = targetFrame.midX - sourceFrame.midX
            let dy = targetFrame.midY - sourceFrame.midY
            let targetTransform = CGAffineTransform(scaleX: scaleX, y: scaleY)
                .concatenating(CGAffineTransform(translationX: dx, y: dy))

            fromView.layer.cornerRadius = 12
            fromView.layer.cornerCurve = .continuous
            fromView.layer.masksToBounds = true

            UIView.animate(
                withDuration: animationDuration,
                delay: 0,
                options: [.curveEaseInOut, .beginFromCurrentState]
            ) {
                dimmingView.alpha = 0
                fromView.transform = targetTransform
            } completion: { finished in
                dimmingView.removeFromSuperview()
                transitionContext.completeTransition(finished && !transitionContext.transitionWasCancelled)
                fromView.transform = .identity
                fromView.layer.cornerRadius = 0
                fromView.layer.masksToBounds = false
            }
            return
        }

        UIView.animate(
            withDuration: animationDuration,
            delay: 0,
            options: [.curveEaseIn, .beginFromCurrentState]
        ) {
            dimmingView.alpha = 0
            fromView.alpha = 0
            fromView.transform = CGAffineTransform(scaleX: 0.985, y: 0.985)
        } completion: { finished in
            dimmingView.removeFromSuperview()
            fromView.alpha = 1
            fromView.transform = .identity
            transitionContext.completeTransition(finished && !transitionContext.transitionWasCancelled)
        }
    }
}
