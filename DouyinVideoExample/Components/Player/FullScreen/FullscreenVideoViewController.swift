//
//  转场机制（容器脱离约束 → frame 动画 → 装回约束、先转屏再动画、容器铺满 window）参考自
//  AlloyPlayer (https://github.com/sunimp/AlloyPlayer)，MIT License, Copyright (c) 2026 Sun。
//
import UIKit
import AVFoundation
import SnapKit
import os.log

/// 全屏视频播放控制器，负责承载系统播放器并管理交互控制
class FullscreenVideoViewController: UIViewController, DYOrientationConfigurable {

    // MARK: - Properties
    
    /// 当前播放的视频地址
    private let videoURL: URL
    /// 进入全屏时的视频起始时间，单位秒
    private let currentTime: TimeInterval
    /// 视频宽高比，用于按比例扩展布局
    private let aspectRatio: Double?
    /// 进入全屏前的画面填充方式，退出时恢复，保证列表小窗观感不变
    private var gravityBeforeFullscreen: DYVideoGravity = .aspectFit
    /// 播放器依赖，由外部注入
    /// 使用 DYVideoPlayerSession 协议，支持容器迁移、URL 比对等全屏场景所需能力
    private var player: DYVideoPlayerSession
    /// 事件订阅句柄：随本控制器释放自动注销，无需手写 remove
    private var playerSubscription: DYVideoPlayerSubscription?
    /// 交互侧配置（控件自动隐藏时长 / 手势速度阈值），由组合根注入
    private let uiConfiguration: PlayerKitConfiguration.UI
    /// 缓存播放编排（与列表共用同一实现，保证单一控制流）
    private let playback: DYPlaybackCoordinating
    /// 方向闸门：全屏期间打开横屏，其余页面锁竖屏（由组合根注入）
    private let orientationGate: PlayerOrientationGate
    /// 退出流程状态：回正 → dismiss 只允许执行一次
    private var isExiting = false
    /// 进场等待旋转完成：强制横屏时先转屏、等真实回调到了再展开
    private var pendingEntryAfterRotation = false
    /// 退场等待回正完成：先回正、再收缩（与参考项目一致）
    private var pendingExitAfterRotation = false
    /// 退出序列已开始（回正 → 收缩 → 收尾）防重入。
    /// 与 `isExiting` 分开：`isExiting` 会改变方向声明，必须等收缩结束才能置位。
    private var isExitSequenceStarted = false
    private var hasDismissed = false
    /// 请求退出的回调（由浮层控制器实现：形变 → 迁回 → 收窗）
    var onRequestClose: (() -> Void)?
    /// 横屏退出的阶段一：请浮层把画面缩到目标卡片，完成后回调（随后才发回正请求）
    var onBeginExitShrink: ((@escaping () -> Void) -> Void)?
    /// 横屏退出的阶段三：回正完成后请浮层对齐 + 淡出 + 迁移 + 收窗
    var onFinishExit: (() -> Void)?
    
    /// 承载播放器画面的容器视图
    private lazy var playerContainerView: UIView = {
        let view = UIView()
        view.backgroundColor = .black
        return view
    }()
    
    /// 关闭全屏播放的按钮
    private lazy var closeButton: UIButton = {
        let btn = UIButton(type: .custom)
        btn.setImage(UIImage(systemName: "xmark"), for: .normal)
        btn.tintColor = .white
        btn.backgroundColor = UIColor.black.withAlphaComponent(0.5)
        btn.layer.cornerRadius = 20
        btn.addTarget(self, action: #selector(handleClose), for: .touchUpInside)
        return btn
    }()
    
    /// 显示播放进度和缓冲进度的进度条
    private let progressBar = VideoProgressBar()
    /// 显示当前播放时间与总时长的标签
    private let timeLabel: UILabel = {
        let label = UILabel()
        label.textColor = .white
        label.font = UIFont.systemFont(ofSize: 12)
        label.textAlignment = .left
        label.text = "00:00/00:00"
        return label
    }()
    /// 倍速播放按钮
    private let speedButton: UIButton = {
        let button = UIButton(type: .system)
        button.setTitle("倍速", for: .normal)
        button.setTitleColor(.white, for: .normal)
        button.titleLabel?.font = UIFont.systemFont(ofSize: 12)
        return button
    }()
    /// 倍速选项容器视图
    private let speedSelectorContainerView = UIView()
    /// 长按快进时显示当前倍速提示的视图
    private let speedTipView = ShortPlayerSpeedTipView()
    /// 支持的播放倍速列表
    private let speedOptions: [Float] = [0.75, 1.0, 1.25, 1.5, 2.0]
    /// 当前倍速选择器是否可见
    private var isSpeedSelectorVisible: Bool = false
    /// 是否处于长按加速播放状态
    private var isFastPlayingByLongPress: Bool = false
    /// 当前播放倍速
    private var currentSpeed: Float = 1.0
    /// 是否正在手动拖拽进度条
    private var isDraggingProgress: Bool = false
    /// 播放控制元素的总容器视图
    private let controlsContainerView = UIView()
    /// 当前控制层是否处于展示状态
    private var areControlsVisible: Bool = false
    /// 控制层自动隐藏定时器
    private var controlsAutoHideTimer: Timer?
    /// 中间播放按钮的播放图标
    private let centerPlayPlayImage = UIImage(named: "longvideo_icon_play")
    /// 中间播放按钮的暂停图标
    private let centerPlayPauseImage = UIImage(named: "longvideo_icon_pause")
    /// 中间控制播放/暂停的按钮
    private lazy var centerPlayButton: UIButton = {
        let button = UIButton(type: .custom)
        button.setImage(centerPlayPlayImage, for: .normal)
        button.tintColor = .white
        button.backgroundColor = UIColor.black.withAlphaComponent(0.5)
        button.layer.cornerRadius = 32
        button.isHidden = true
        return button
    }()
    /// 滑动调节亮度、音量、进度时的提示浮层
    private let gestureHUDView = FullscreenGestureHUDView()
    /// 画面滑动手势控制器
    private lazy var gestureController = FullscreenVideoGestureController(
        hudView: gestureHUDView,
        speedThreshold: uiConfiguration.gestureSpeedThreshold
    )

    /// 控制器释放时的日志，便于排查内存是否正确释放
    deinit {
        // 兜底：任何异常路径离开时都要复位闸门，避免列表页残留横屏能力。
        // 订阅句柄随属性释放自动注销；通知观察者需要手动移除。
        orientationGate.exitFullscreen()
        NotificationCenter.default.removeObserver(self)
        controlsAutoHideTimer?.invalidate()
        AppLog.ui.debug("FullscreenVideoViewController deinit")
    }

    // MARK: - Initialization
    
    /// 初始化全屏播放控制器
    ///
    /// 方向语义：进入后跟随设备——竖着拿就是竖屏全屏，横过来自动切横向全屏。
    /// 方向声明不在这里指定，统一由 `PlayerOrientationGate` + 本控制器的
    /// `supportedInterfaceOrientations` 决定。
    /// - Parameters:
    ///   - videoURL: 视频播放地址
    ///   - currentTime: 初始播放进度，单位秒
    ///   - aspectRatio: 视频宽高比信息
    ///   - player: 播放器会话
    ///   - playback: 播放编排
    ///   - uiConfiguration: 交互侧配置（自动隐藏时长 / 手势阈值）
    ///   - orientationGate: 方向闸门
    init(
        videoURL: URL,
        currentTime: TimeInterval,
        aspectRatio: Double?,
        player: DYVideoPlayerSession,
        playback: DYPlaybackCoordinating,
        uiConfiguration: PlayerKitConfiguration.UI = .init(),
        orientationGate: PlayerOrientationGate
    ) {
        self.videoURL = videoURL
        self.currentTime = currentTime
        self.aspectRatio = aspectRatio
        self.player = player
        self.playback = playback
        self.uiConfiguration = uiConfiguration
        self.orientationGate = orientationGate
        super.init(nibName: nil, bundle: nil)
    }
    
    /// 不支持从 Storyboard 构建
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Lifecycle

    /// 视图加载完成，配置 UI 与手势，并开始播放
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        setupUI()
        configureProgressBarCallbacks()
        speedButton.addTarget(self, action: #selector(handleSpeedButtonTapped), for: .touchUpInside)
        let longPressGesture = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPressGesture.minimumPressDuration = 0.3
        longPressGesture.delegate = self
        view.addGestureRecognizer(longPressGesture)
        configureFullscreenGestureController()
        let singleTapGesture = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
        singleTapGesture.numberOfTapsRequired = 1
        let doubleTapGesture = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTapGesture.numberOfTapsRequired = 2
        singleTapGesture.require(toFail: doubleTapGesture)
        singleTapGesture.delegate = self
        doubleTapGesture.delegate = self
        view.addGestureRecognizer(singleTapGesture)
        view.addGestureRecognizer(doubleTapGesture)
        centerPlayButton.addTarget(self, action: #selector(handleCenterPlayButtonTapped), for: .touchUpInside)
        playerSubscription = player.multicastDelegate.subscribe(self)
        currentSpeed = playback.configuration.playbackRate
        updateSpeedButtonTitle()
        registerSystemInterruptionObservers()
        gravityBeforeFullscreen = playback.configuration.videoGravity
        playVideo()
    }

    /// 内容页已挂到宿主 window（不再是子控制器，VC 生命周期回调不会触发）：
    /// 进入时的初始化统一由浮层在这里驱动。
    func didAttachToWindow() {
        // 此时内容页 view 已加入 window 且有真实尺寸，先做一次布局再校验播放器视图归属。
        view.layoutIfNeeded()
        ensurePlayerViewAttached()
        orientationGate.enterFullscreen(orientationMask: fullscreenOrientations)
        refreshInterfaceOrientations()

        // 诊断：确认构建产物里的方向声明与闸门状态。
        // 若 plistOrientations 只有 Portrait，说明构建设置覆盖了 Info.plist（会导致无法横屏）。
        // 用 `Any` 打印：构建设置生成的键可能是字符串，源 Info.plist 里是数组，两种都能看到。
        let plistOrientations = Bundle.main.object(forInfoDictionaryKey: "UISupportedInterfaceOrientations").map { "\($0)" } ?? "nil"
        // os.Logger 的插值参数是 escaping autoclosure：闭包里引用实例属性必须显式写 self.，
        // 否则报 "Reference to property 'xxx' in closure requires explicit use of 'self'"。
        // 这里统一先取局部常量再插值，比每条日志堆 self. 干净。
        let gateActive = orientationGate.isFullscreenActive
        let declared = supportedInterfaceOrientations.rawValue
        let forceLandscape = forcesLandscape
        AppLog.ui.info("Fullscreen appear: plistOrientations=\(plistOrientations, privacy: .public), gateActive=\(gateActive, privacy: .public), declared=\(declared, privacy: .public), forceLandscape=\(forceLandscape, privacy: .public)")

        updateCloseButtonLayout()
        showControls(animated: false)
        scheduleControlsAutoHide()
        logPlayerAttachment(stage: "didAttachToWindow")
    }

    /// 宿主 window 尺寸 / 安全区变化后（旋转完成、状态栏显隐）重排控件。
    ///
    /// 不再依赖 `viewWillTransition` / `viewDidLayoutSubviews` / `viewSafeAreaInsetsDidChange`：
    /// 内容页的 view 只作为普通子视图挂在容器里，不在 VC 层级中，这些回调不会触发。
    /// 改由浮层在轮询确认方向变化之后调用。
    func containerDidResize() {
        updateCloseButtonLayout()
        let windowSize = view.window?.bounds.size ?? .zero
//        AppLog.ui.info("Fullscreen resize: view=\(view.bounds.size.dyLogString, privacy: .public), window=\(windowSize.dyLogString, privacy: .public), container=\(playerContainerView.frame.size.dyLogString, privacy: .public), orientation=\(currentOrientationMask.rawValue, privacy: .public)")
    }

    /// 全屏期间声明本页允许的方向；退出流程一开始就只声明竖屏，保证回正不被拦住
    var dySupportedOrientations: UIInterfaceOrientationMask {
        return isExiting ? .portrait : fullscreenOrientations
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        return isExiting ? .portrait : fullscreenOrientations
    }

    override var shouldAutorotate: Bool {
        return true
    }

    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation {
        // 强制横屏：直接要求横向展示（必须落在 supportedInterfaceOrientations 内）
        if forcesLandscape, !isExiting {
            return .landscapeRight
        }
        // 跟随设备：present 时保持当前方向，不强制转屏（.unknown 时退回竖屏，避免非法值）
        guard let orientation = view.window?.windowScene?.interfaceOrientation,
              orientation != .unknown else {
            return .portrait
        }
        return orientation
    }

    // MARK: - 全屏方向策略

    /// 强制横屏：配置打开且当前视频是横版（宽高比 > 1）时成立
    private var forcesLandscape: Bool {
        return uiConfiguration.shouldForceLandscape(aspectRatio: aspectRatio)
    }

    /// 全屏期间允许的方向：强制横屏只给横向，否则跟随设备（不含倒置）
    private var fullscreenOrientations: UIInterfaceOrientationMask {
        return forcesLandscape ? .landscape : .allButUpsideDown
    }

    // MARK: - Private Methods

    /// 当前界面方向对应的 mask，用于竖屏全屏 / 横向全屏共用同一套安全区计算
    private var currentOrientationMask: UIInterfaceOrientationMask {
        if let scene = view.window?.windowScene {
            switch scene.interfaceOrientation {
            case .landscapeLeft: return .landscapeLeft
            case .landscapeRight: return .landscapeRight
            case .portraitUpsideDown: return .portraitUpsideDown
            default: return .portrait
            }
        }
        return view.bounds.height >= view.bounds.width ? .portrait : .landscapeRight
    }

    // MARK: - Exit（先回正，再 dismiss）

    /// 退出全屏
    ///
    /// 顺序固定（与参考项目 `exitFullscreen` 一致：先回正、再收缩）：
    /// 归还长按倍速 → 收控制层 → 阶段一：改声明 + 收闸门 + 请求回正，等系统真正回正
    /// （期间容器仍铺满、随 window bounds 变化，画面跟着系统转场动画转）
    /// → 阶段二：竖屏几何下把容器重设为全屏尺寸，再收缩到 cell 矩形
    /// → 阶段三：对齐 → 迁回播放器视图 → 移除容器。
    /// 竖屏退出没有旋转阶段，直接交给浮层收缩或淡出。
    private func beginExit() {
        guard !isExitSequenceStarted, !hasDismissed else { return }
        isExitSequenceStarted = true
        // 退出开始时的几何只取一次，避免中途被刷新
        let wasPortrait = isPortraitLayout
        cancelControlsAutoHide()
        // 退出期间只留画面：控制层立刻收掉，避免收缩/回正时控件按新安全区重排闪一下
        hideControls(animated: false)
        hideSpeedSelector()
        if isFastPlayingByLongPress {
            isFastPlayingByLongPress = false
            player.setPlaybackRate(currentSpeed)
            speedTipView.hideSpeedView()
        }

        if wasPortrait {
            // 竖屏退出：没有旋转阶段，直接交给浮层做收缩（或淡出）收尾
            // 闸门与页面声明同时回竖屏，二者紧挨着做，避免"页面已锁竖屏、App 级还允许横屏"的空交集
            isExiting = true
            orientationGate.exitFullscreen()
            refreshInterfaceOrientations()
            performDismiss()
            return
        }

        // 横屏退出：**先回正、再收缩**（与参考项目 `exitFullscreen` 完全一致）。
        // 回正期间容器仍铺满、随 window bounds 变化，画面跟着系统标准转场动画一起转。
        //
        // 注意：这里**不再**切 `.aspectFill`。收缩的目标是卡片比例，切到 aspectFill 会把
        // 最后一帧裁到容器高度，看起来像"被拉成设备高度"；保持进入时的填充方式最稳，
        // 迁回 cell 前由 `restorePlaybackAfterExit()` 恢复成进入前的值。
        requestPortraitForExit()
    }

    /// 阶段一：改声明 + 收闸门 + 请求回正，等系统真正回正完成
    private func requestPortraitForExit() {
        guard !pendingExitAfterRotation else { return }
        isExiting = true
        orientationGate.exitFullscreen()
        refreshInterfaceOrientations()

        guard #available(iOS 16.0, *), let scene = view.window?.windowScene else {
            // iOS 15：私有 KVC 触发回正（见 rotateWithDeviceOrientation 的说明）
            pendingExitAfterRotation = true
            rotateWithDeviceOrientation(to: .portrait)
            beginShrinkAfterRotation()
            return
        }
        if isScenePortrait {
            beginShrinkAfterRotation()
            return
        }
        pendingExitAfterRotation = true
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { [weak self] _ in
            self?.beginShrinkAfterRotation()
        }
        // 与进场同口径：主动等场景方向真的变回竖屏（20ms × 30，先到先得）
        waitForPortraitForExit(remaining: 30)
    }

    /// 场景当前是否是竖屏
    private var isScenePortrait: Bool {
        guard let scene = view.window?.windowScene else { return true }
        return scene.interfaceOrientation == .portrait || scene.interfaceOrientation == .portraitUpsideDown
    }

    /// 退出收缩前的几何就绪判定。
    ///
    /// `windowScene.interfaceOrientation` 的翻转**早于**布局完成，只看它会拿到"方向已是竖屏、
    /// window/容器仍是横屏尺寸"的中间态，收缩就会从放大的横屏 frame 猛缩回去。
    /// 因此这里额外要求 window.bounds 也已经是竖屏几何。
    private var isExitGeometryReady: Bool {
        guard isScenePortrait else { return false }
        guard let window = view.window else { return true }
        return window.bounds.height >= window.bounds.width
    }

    private func waitForPortraitForExit(remaining: Int) {
        guard pendingExitAfterRotation else { return }
        if isExitGeometryReady || remaining <= 0 {
            beginShrinkAfterRotation()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in
            self?.waitForPortraitForExit(remaining: remaining - 1)
        }
    }

    /// 阶段二：回正完成后，在竖屏几何下把容器重设为全屏尺寸，再交给浮层做收缩
    private func beginShrinkAfterRotation() {
        guard pendingExitAfterRotation else { return }
        pendingExitAfterRotation = false
        syncGeometryToWindow()
        containerDidResize()
        containerDidResize()
        onBeginExitShrink? { [weak self] in
            self?.requestPortraitAfterShrink()
        }
    }

    /// 阶段三：收缩结束 → 交接出去（对齐、迁回播放器视图、移除容器）
    private func requestPortraitAfterShrink() {
        onFinishExit?()
    }

    /// 通知系统重新读取本页的方向声明。
    /// `setNeedsUpdateOfSupportedInterfaceOrientations()` 是 iOS 16+ API，
    /// 低版本退化为 `attemptRotationToDeviceOrientation()`（本项目最低支持 15.6）。
    private func refreshInterfaceOrientations() {
        if #available(iOS 16.0, *) {
            // 与参考项目一致：先让宿主 window 的顶层控制器重读方向声明，再请场景几何更新
            view.window?.rootViewController?.dy_topVisibleViewController
                .setNeedsUpdateOfSupportedInterfaceOrientations()
            setNeedsUpdateOfSupportedInterfaceOrientations()
        } else {
            UIViewController.attemptRotationToDeviceOrientation()
        }
    }

    /// iOS 15 及以下的转屏请求。
    ///
    /// 与参考项目 `InterfaceOrientationCoordinator.rotateWithDeviceOrientation` 一致：
    /// 直接把 `UIDevice.current` 的 `orientation` 键改写，再触发系统重算。
    /// ⚠️ 注意：`setValue(_:forKey: "orientation")` 是**私有 KVC**，存在 App Store 审核风险，
    /// 因此只在 iOS 16 以下使用；16+ 一律走 `requestGeometryUpdate` + 轮询。
    private func rotateWithDeviceOrientation(to orientation: UIInterfaceOrientation) {
        UIDevice.current.setValue(orientation.rawValue, forKey: "orientation")
        UIViewController.attemptRotationToDeviceOrientation()
    }

    /// 系统（设备方向观察者）请求退出全屏
    func requestExitFromSystem() {
        beginExit()
    }

    /// 当前是否竖屏布局
    private var isPortraitLayout: Bool {
        return view.bounds.height >= view.bounds.width
    }

    private func performDismiss() {
        guard !hasDismissed else { return }
        hasDismissed = true
        // 交给浮层控制器：形变到原 cell → 迁回播放器视图 → 收窗。
        // 本页不再自己 dismiss（浮层不是 present 出来的，没有 dismiss 可调）。
        onRequestClose?()
    }

    // MARK: - 浮层转场（对齐 AlloyPlayer 的做法：先脱离约束 → frame 动画 → 动画结束再装回约束）
    //
    // 为什么不用 transform：
    // 1. 非等比缩放会拉伸 AVPlayerLayer 的画面（视频变形）；
    // 2. transform 的位移是相对父视图 bounds 的绝对值，一旦中途发生旋转，bounds 变了，
    //    同一 transform 映射到的屏幕位置就全错，动画结束后会"从小突然变大"；
    // 3. 对约束驱动的容器做 transform，子视图布局在动画中反复重排，画面会闪。
    // AlloyPlayer 的 FullscreenCoordinator 用的是"视图 frame 动画 + 约束装卸"，这里照搬该机制。

    /// 转场时长（与参考项目一致：0.25 ~ 0.28s）
    private static let transitionDuration: TimeInterval = 0.25

    /// 容器当前是否处于 frame 模式（约束已被摘掉）
    private var isContainerInFrameMode = false

    /// 进场起点重算：转屏后需要按新的几何重新取原 cell 的位置
    /// （对应参考项目 rotate 之后的 updateFullscreenContainerFrame）
    var entrySourceRectProvider: (() -> CGRect)?
    /// 进场展开前请浮层把容器与内容页 view 同步到 window.bounds
    /// （容器不在本页手里，不显式同步就会用旋转前的旧尺寸）
    var onSyncHostGeometry: (() -> Void)?

    /// 进场准备：容器摘掉四边约束、切到 frame 模式，并摆到本页坐标里的起点矩形
    func prepareEntry(from sourceRect: CGRect) {
        view.layoutIfNeeded()
        // 与参考项目一致：摆位放在 performWithoutAnimation 里，避免隐式动画把起点也做一次过渡
        UIView.performWithoutAnimation {
            detachContainerConstraints()
            playerContainerView.frame = sourceRect
            view.layoutIfNeeded()
        }
    }

    /// 进场动画：容器 frame 从起点撑满整页
    func runEntry(completion: (() -> Void)? = nil) {
        UIView.animate(
            withDuration: Self.transitionDuration,
            delay: 0,
            options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction]
        ) {
            self.playerContainerView.frame = self.view.bounds
            self.view.layoutIfNeeded()
        } completion: { _ in
            self.attachContainerConstraints()
            completion?()
        }
    }

    /// 退场动画：容器 frame 收缩到目标矩形；结束后由调用方把画面迁回 cell 并收窗
    func runExit(to targetRect: CGRect, completion: @escaping () -> Void) {
        view.layoutIfNeeded()
        detachContainerConstraints()
        UIView.animate(
            withDuration: Self.transitionDuration,
            delay: 0,
            options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction]
        ) {
            self.playerContainerView.frame = targetRect
            // 背景同步淡出：收缩过程中露出的应该是列表，而不是一块黑
            self.view.backgroundColor = UIColor.black.withAlphaComponent(0)
            self.view.layoutIfNeeded()
        } completion: { _ in
            completion()
        }
    }

    /// 强制横屏：先把窗口转到横向，等真实的旋转回调到了再展开。
    /// 与参考项目"先 rotate、再 animateTransition"的先后次序一致；
    /// 旋转与展开并行是"旋转后又从小变大"的直接成因。
    func requestEntryLandscape() {
        guard forcesLandscape else {
            runEntry()
            return
        }
        if let orientation = view.window?.windowScene?.interfaceOrientation, orientation.isLandscape {
            runEntry()
            return
        }
        // 低版本交回给系统按声明旋转，这里不阻塞进场
        guard #available(iOS 16.0, *), let scene = view.window?.windowScene else {
            // iOS 15：与参考项目一致，靠 UIDevice 的私有 KVC 触发转屏
            rotateWithDeviceOrientation(to: .landscapeRight)
            runEntry()
            return
        }
        pendingEntryAfterRotation = true
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight)) { [weak self] error in
            guard let self else { return }
            AppLog.ui.error("Fullscreen entry rotate failed: \(String(describing: error), privacy: .public)")
            // 系统拒绝/窗口不可用：立刻按当前几何完成进场，不能卡在"容器还在小窗位置"
            self.finishPendingEntry()
        }
        // 关键：不能只依赖 viewWillTransition。
        // 几何更新后宿主控制器不一定收到 viewWillTransition(to:with:)，
        // 容器就会永远停在进场起点（画面缩在左上角、其余全黑）。
        // 参考项目 AlloyPlayer 的 InterfaceOrientationCoordinator 同样不信任转场回调，
        // 而是用 waitForOrientation 主动等场景方向真正变成目标值（20ms × 30 上限）。
        waitForLandscape(remaining: 30)
    }

    /// 场景当前是否已经是横向
    private var isSceneLandscape: Bool {
        guard let scene = view.window?.windowScene else { return false }
        return scene.interfaceOrientation == .landscapeLeft || scene.interfaceOrientation == .landscapeRight
    }

    /// 进场展开前的几何就绪判定：场景已是横向 **且** window 尺寸也已是横向。
    /// 只看 `interfaceOrientation` 会在布局完成前就返回 true，起点矩形仍按竖屏几何算。
    private var isEntryGeometryReady: Bool {
        guard isSceneLandscape else { return false }
        guard let window = view.window else { return true }
        return window.bounds.width >= window.bounds.height
    }

    /// 主动等待转屏完成（先到先得，最长约 600ms，与参考项目同口径）
    private func waitForLandscape(remaining: Int) {
        guard pendingEntryAfterRotation else { return }
        if isEntryGeometryReady || remaining <= 0 {
            finishPendingEntry()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in
            self?.waitForLandscape(remaining: remaining - 1)
        }
    }

    /// 转屏完成（或超时/失败）后的收尾：按新几何重取起点 → 展开。
    /// 对应参考项目 rotate 之后的 updateFullscreenContainerFrame()。
    private func finishPendingEntry() {
        guard pendingEntryAfterRotation else { return }
        pendingEntryAfterRotation = false
        // 先把容器与内容页 view 对齐到当前 window 几何，再重取起点
        onSyncHostGeometry?()
        // 窗口刚建好时 rootVC 的 view 可能还停留在旧尺寸：先把几何对齐到 window，
        // 否则起点矩形会按旧 bounds 换算，容器尺寸/坐标全错（真机上表现为画面缩小且侧转）
        if let window = view.window, view.bounds.size != window.bounds.size {
            view.frame = window.bounds
        }
        if let rect = entrySourceRectProvider?() {
            prepareEntry(from: rect)
        }
        containerDidResize()
        runEntry()
    }

    /// 按当前 window 几何强制同步本页与播放器容器的 frame。
    ///
    /// 不依赖 `autoresizingMask`：容器挂在 window 上，窗口 bounds 变化后子视图的自动拉伸
    /// 与"方向已翻转"之间存在时间差，收缩若在差内开始就会用旧的横屏尺寸。
    func syncGeometryToWindow() {
        guard let window = view.window else { return }
        UIView.performWithoutAnimation {
            if view.bounds.size != window.bounds.size {
                view.frame = window.bounds
            }
            attachContainerConstraints()
            playerContainerView.frame = view.bounds
            view.layoutIfNeeded()
        }
    }

    /// 摘掉容器的四边约束，切到 frame 模式
    private func detachContainerConstraints() {
        guard !isContainerInFrameMode else { return }
        isContainerInFrameMode = true
        playerContainerView.snp.removeConstraints()
        playerContainerView.translatesAutoresizingMaskIntoConstraints = true
    }

    /// 动画结束把四边约束装回去（frame 模式只用于转场期间）
    private func attachContainerConstraints() {
        guard isContainerInFrameMode else { return }
        isContainerInFrameMode = false
        playerContainerView.snp.remakeConstraints { make in
            make.edges.equalToSuperview()
        }
        playerContainerView.translatesAutoresizingMaskIntoConstraints = false
        view.layoutIfNeeded()
    }

    /// 退出后恢复进全屏前的填充方式（在容器迁回 cell 之前调用，小窗观感不变）
    func restorePlaybackAfterExit() {
        updatePlaybackConfiguration { $0.videoGravity = self.gravityBeforeFullscreen }
    }

    /// 退出分段日志：收缩结束 / 迁移前后各打一次，确认中间没有"回到全屏尺寸"的帧。
    func logExitGeometry(stage: String) {
        let playerView = playerContainerView.subviews.first
        AppLog.ui.info("Fullscreen exit stage=\(stage, privacy: .public): content=\(self.view.bounds.size.dyLogString, privacy: .public), container=\(self.playerContainerView.frame.dyLogString, privacy: .public), containerMode=\(self.isContainerInFrameMode, privacy: .public), playerView=\(playerView?.frame.dyLogString ?? "nil", privacy: .public), gravity=\(String(describing: self.playback.configuration.videoGravity), privacy: .public)")
    }

    /// 退出日志：核对播放器视图迁回后的真实几何。
    ///
    /// 现象"画面高度等于设备高度"通常来自两处：① 迁移时播放器视图仍带着全屏高度的 frame，
    /// 约束还没生效就先被下一帧渲染；② 填充方式仍停在 `.aspectFill`，把画面拉满整个容器。
    /// 这里把 cell 容器、它的子视图（播放器视图）以及当前 gravity 一并打出来。
    func logPostExitGeometry(cellContainer: UIView) {
        let subviews = cellContainer.subviews
            .map { "\(type(of: $0))=\($0.frame.dyLogString)" }
            .joined(separator: " | ")
        AppLog.ui.info("Fullscreen exit geometry: cellContainer=\(cellContainer.frame.dyLogString, privacy: .public), bounds=\(cellContainer.bounds.dyLogString, privacy: .public), inWindow=\(cellContainer.window != nil, privacy: .public), subviews=[\(subviews, privacy: .public)], gravity=\(String(describing: self.playback.configuration.videoGravity), privacy: .public), containerFrameMode=\(self.isContainerInFrameMode, privacy: .public)")
    }

    private func hideSpeedSelector() {
        isSpeedSelectorVisible = false
        speedSelectorContainerView.isHidden = true
    }

    // MARK: - 系统中断（来电 / 切后台 / 锁屏）

    private func registerSystemInterruptionObservers() {
        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(handleAppWillResignActive),
            name: UIApplication.willResignActiveNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleAudioSessionInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
    }

    @objc private func handleAppWillResignActive() {
        // 切后台、锁屏、来电、下拉控制中心都会走到这里
        pauseForSystemEvent(reason: "willResignActive")
    }

    @objc private func handleAudioSessionInterruption(_ notification: Notification) {
        guard let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              AVAudioSession.InterruptionType(rawValue: rawType) == .began else { return }
        pauseForSystemEvent(reason: "audioInterruption")
    }

    /// 只暂停并亮出控件，不自动恢复播放（避免回前台/挂断后突然出声）
    private func pauseForSystemEvent(reason: String) {
        guard player.state == .playing else { return }
        player.pause()
        AppLog.player.info("Fullscreen paused by system event: \(reason, privacy: .public)")
        showControls(animated: false)
        cancelControlsAutoHide()
    }
    
    /// 构建全屏播放页面的 UI 结构与约束
    private func setupUI() {
        view.addSubview(playerContainerView)
        playerContainerView.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }
        
        view.addSubview(controlsContainerView)
        controlsContainerView.backgroundColor = .clear
        controlsContainerView.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }
        
        controlsContainerView.addSubview(progressBar)
        progressBar.snp.makeConstraints { make in
            make.leading.equalTo(view.safeAreaLayoutGuide.snp.leading).offset(44)
            make.trailing.equalTo(view.safeAreaLayoutGuide.snp.trailing).offset(-44)
            make.bottom.equalTo(view.safeAreaLayoutGuide.snp.bottom).offset(-24)
            make.height.equalTo(2)
        }
        
        controlsContainerView.addSubview(timeLabel)
        timeLabel.snp.makeConstraints { make in
            make.leading.equalTo(progressBar.snp.leading)
            make.bottom.equalTo(progressBar.snp.top).offset(-8)
        }
        
        controlsContainerView.addSubview(speedButton)
        speedButton.snp.makeConstraints { make in
            make.trailing.equalTo(progressBar.snp.trailing)
            make.centerY.equalTo(timeLabel.snp.centerY)
        }
        
        controlsContainerView.addSubview(speedSelectorContainerView)
        speedSelectorContainerView.isHidden = true
        speedSelectorContainerView.backgroundColor = UIColor.black.withAlphaComponent(0.8)
        speedSelectorContainerView.layer.cornerRadius = 8
        speedSelectorContainerView.snp.makeConstraints { make in
            make.trailing.equalTo(speedButton.snp.trailing)
            make.bottom.equalTo(speedButton.snp.top).offset(-8)
        }
        setupSpeedSelector()
        
        controlsContainerView.addSubview(speedTipView)
        speedTipView.snp.makeConstraints { make in
            make.size.equalTo(CGSize(width: ShortPlayerSpeedTipView.viewWidth, height: ShortPlayerSpeedTipView.viewHeight))
            make.centerX.equalToSuperview()
            make.bottom.equalTo(progressBar.snp.top).offset(-20)
        }
        
        controlsContainerView.addSubview(closeButton)
        updateCloseButtonLayout()
        
        view.addSubview(centerPlayButton)
        centerPlayButton.snp.makeConstraints { make in
            make.center.equalToSuperview()
            make.width.height.equalTo(64)
        }

        view.addSubview(gestureHUDView)
        gestureHUDView.snp.makeConstraints { make in
            make.center.equalToSuperview()
            make.width.equalTo(168)
            make.height.equalTo(92)
        }

        hideControls(animated: false)
    }

    private func updateCloseButtonLayout() {
        guard closeButton.superview != nil else { return }
        let layout = DYLayoutMetrics.fullscreenCloseButtonLayout(for: self)
        closeButton.snp.remakeConstraints { make in
            make.leading.equalToSuperview().offset(layout.leading)
            make.top.equalToSuperview().offset(layout.top)
            make.width.height.equalTo(layout.size)
        }
    }
    
    /// 在播放器容器中开始播放当前视频
    private func playVideo() {
        updatePlaybackConfiguration { configuration in
            configuration.videoGravity = .aspectFit
        }
        // 全屏只是迁移当前播放画面，不要通过播放服务重新 play/seek：
        // 即使传入同一个实例，重复 seek 也可能在视图迁移期间让 AVPlayerLayer 暂时没有可显示帧。
        // 直接迁移注入的会话，保证这里操作的就是首页正在显示的那个播放器。
        if player.isPlaying(url: videoURL) {
            player.updateContainer(playerContainerView)
            if player.state != .playing {
                player.resume()
            }
        } else {
            // 只有播放器确实不属于目标视频时才重新加载，并明确使用注入实例。
            playback.playWithCache(
                originalURL: videoURL,
                in: playerContainerView,
                seekTo: currentTime,
                use: player,
                forceReload: false
            )
        }
        // 明确按当前实例的播放器视图做归属校验，确保画面挂进全屏容器。
        // 真正的尺寸修正由 didAttachToWindow 里的第二次 ensure 完成。
        ensurePlayerViewAttached()
    }

    /// 确保播放器视图真的挂在全屏容器里。
    ///
    /// `playVideo()` 在 `viewDidLoad` 阶段执行，此时内容页还没挂到 window；
    /// 进入 window 后再校验一次真实的播放器视图归属并重新布局。
    func ensurePlayerViewAttached() {
        view.layoutIfNeeded()
        // 身份校验必须用"当前实例的播放器视图"，不能用 `containerView`：
        // 对象池切换实例后，新实例的 containerView 可能还是上一个视频的容器，
        // 仅比较容器会误判成"已挂好"，于是新画面留在 cell 里、全屏只剩黑底。
        let playerView = player.attachedPlayerView
        let attachedToContainer = playerView?.superview === playerContainerView
        if !attachedToContainer {
            AppLog.ui.warning("Fullscreen player view not in container, remigrating: player=\(String(ObjectIdentifier(self.player).hashValue, radix: 16), privacy: .public), url=\(String(describing: self.player.currentURL?.lastPathComponent), privacy: .public), playerView=\(playerView.map { String(ObjectIdentifier($0).hashValue, radix: 16) } ?? "nil", privacy: .public), currentSuperview=\(playerView?.superview.map { String(ObjectIdentifier($0).hashValue, radix: 16) } ?? "nil", privacy: .public)")
            player.updateContainer(playerContainerView)
        }
        // 控件层覆盖在容器之上，但播放器视图必须先确保在容器内可见。
        // `updateContainer` 负责迁移和约束，这里只修正显示状态与同容器内的层级。
        playerContainerView.isHidden = false
        playerContainerView.alpha = 1
        player.attachedPlayerView?.isHidden = false
        player.attachedPlayerView?.alpha = 1
        if let attachedPlayerView = player.attachedPlayerView,
           attachedPlayerView.superview === playerContainerView {
            playerContainerView.bringSubviewToFront(attachedPlayerView)
        }
        // 清掉全屏容器里不属于当前实例的残留视图（上一个视频、旧实例留下的画面）
        for subview in playerContainerView.subviews where subview !== player.attachedPlayerView {
            subview.removeFromSuperview()
        }
        playerContainerView.layoutIfNeeded()
    }

    /// 进入前后打印播放器视图的真实归属与几何，用于区分"没挂上 / 尺寸为零 / 被遮住"
    func logPlayerAttachment(stage: String) {
        let playerView = playerContainerView.subviews.first
        let attached = playerView?.superview === playerContainerView
        let subviews = playerContainerView.subviews
            .map { "\(type(of: $0))=\($0.frame.dyLogString)" }
            .joined(separator: " | ")
        let playerID = String(ObjectIdentifier(self.player).hashValue, radix: 16)
        let playerViewID = playerView.map { String(ObjectIdentifier($0).hashValue, radix: 16) } ?? "nil"
        let superviewID = playerView?.superview.map { String(ObjectIdentifier($0).hashValue, radix: 16) } ?? "nil"
        let url = player.currentURL?.lastPathComponent ?? "nil"
        AppLog.ui.info("Fullscreen player attach stage=\(stage, privacy: .public): player=\(playerID, privacy: .public), playerView=\(playerViewID, privacy: .public), superview=\(superviewID, privacy: .public), url=\(url, privacy: .public), attached=\(attached, privacy: .public), frame=\(playerView?.frame.dyLogString ?? "nil", privacy: .public), hidden=\(playerView?.isHidden ?? true, privacy: .public), alpha=\(playerView?.alpha ?? -1, privacy: .public), containerBounds=\(self.playerContainerView.bounds.dyLogString, privacy: .public), subviewCount=\(self.playerContainerView.subviews.count, privacy: .public), subviews=[\(subviews, privacy: .public)]")
    }

    /// 播放器视图是否真的挂在全屏容器里。
    /// 退出动画以它为前置条件：视图不在容器里时做收缩动画，中途只会是一块黑。
    var hasAttachedPlayerView: Bool {
        return player.attachedPlayerView?.superview === playerContainerView
    }

    /// 回正完成后，把卡片无动画地对齐到竖屏坐标下的 cell 矩形
    func alignCard(to rect: CGRect) {
        UIView.performWithoutAnimation {
            detachContainerConstraints()
            playerContainerView.frame = rect
            view.layoutIfNeeded()
        }
    }

    /// 无来源可回归时整页淡出（不做空放大/缩小）
    func runFadeExit(completion: @escaping () -> Void) {
        UIView.animate(
            withDuration: 0.2,
            delay: 0,
            options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction]
        ) {
            self.view.alpha = 0
        } completion: { _ in
            completion()
        }
    }

    private func updatePlaybackConfiguration(_ update: (inout DYVideoPlayerConfiguration) -> Void) {
        var configuration = playback.configuration
        update(&configuration)
        playback.applyConfiguration(configuration)
    }
    
    @objc private func handleClose() {
        // 先回正再 dismiss（细节见 beginExit）
        beginExit()
    }
}

extension FullscreenVideoViewController {
    /// 配置全屏画面滑动手势，与播放器能力通过回调解耦。
    private func configureFullscreenGestureController() {
        gestureController.contextProvider = { [weak self] in
            guard let self = self else {
                return FullscreenVideoGestureContext(volume: 0, currentTime: 0, duration: 0)
            }
            return FullscreenVideoGestureContext(
                volume: self.player.volume,
                currentTime: self.player.currentTime,
                duration: self.player.duration
            )
        }
        gestureController.excludedViewsProvider = { [weak self] in
            guard let self = self else { return [] }
            return [
                self.centerPlayButton,
                self.closeButton,
                self.progressBar,
                self.speedButton,
                self.speedSelectorContainerView
            ]
        }
        gestureController.onInteractionBegan = { [weak self] kind in
            guard let self = self else { return }
            self.isDraggingProgress = kind == .seek
            self.isSpeedSelectorVisible = false
            self.speedSelectorContainerView.isHidden = true
            self.cancelControlsAutoHide()
        }
        gestureController.onVolumeChanged = { [weak self] volume in
            guard let self = self else { return }
            self.player.isMuted = false
            self.player.volume = volume
            self.updatePlaybackConfiguration { configuration in
                configuration.isMuted = false
                configuration.volume = volume
            }
        }
        gestureController.onSeekPreview = { [weak self] targetTime, totalTime, progress in
            guard let self = self else { return }
            self.progressBar.updateProgress(to: progress, animated: false)
            self.updateTimeLabel(currentTime: targetTime, totalTime: totalTime)
        }
        gestureController.onSeekFinished = { [weak self] targetTime in
            guard let self = self else { return }
            self.isDraggingProgress = false
            self.player.seek(to: targetTime, isPrecise: true, completion: nil)
        }
        gestureController.onInteractionEnded = { [weak self] in
            self?.scheduleControlsAutoHide()
        }
        gestureController.install(on: view)
    }

    /// 配置进度条拖拽相关回调，完成与播放器的联动
    private func configureProgressBarCallbacks() {
        progressBar.didBeginDragging = { [weak self] in
            guard let self = self else { return }
            self.isDraggingProgress = true
            self.showControls(animated: true)
            self.cancelControlsAutoHide()
            // 拖拽开始暂停播放，避免干扰
            self.player.pause()
        }
        progressBar.didChangeProgress = { [weak self] progress in
            guard let self = self else { return }
            let totalTime = self.player.duration
            let currentTime = Double(progress) * totalTime
            self.updateTimeLabel(currentTime: currentTime, totalTime: totalTime)
            
            // 拖拽过程中实时 Seek (非精确)
            self.player.seek(to: currentTime, isPrecise: false, completion: nil)
        }
        progressBar.didEndDragging = { [weak self] progress in
            guard let self = self else { return }
            self.isDraggingProgress = false
            let totalTime = self.player.duration
            let targetTime = Double(progress) * totalTime
            // 拖拽结束使用精确 Seek
            self.player.seek(to: targetTime, isPrecise: true) { finished in
                if finished {
                    self.player.resume()
                }
            }
            self.scheduleControlsAutoHide()
        }
    }
    
    /// 构建倍速选择器内部的按钮布局
    private func setupSpeedSelector() {
        let stackView = UIStackView()
        stackView.axis = .vertical
        stackView.alignment = .fill
        stackView.distribution = .fillEqually
        stackView.spacing = 4
        speedSelectorContainerView.addSubview(stackView)
        stackView.snp.makeConstraints { make in
            make.edges.equalToSuperview().inset(8)
        }
        
        for (index, speed) in speedOptions.enumerated() {
            let button = UIButton(type: .system)
            let title = String(format: "%.2fx", speed)
            button.setTitle(title, for: .normal)
            button.setTitleColor(.white, for: .normal)
            button.titleLabel?.font = UIFont.systemFont(ofSize: 12)
            button.tag = index
            button.addTarget(self, action: #selector(handleSpeedOptionTapped(_:)), for: .touchUpInside)
            stackView.addArrangedSubview(button)
        }
    }
    
    /// 更新时间标签显示的当前时间与总时长
    /// - Parameters:
    ///   - currentTime: 当前播放时间，单位秒
    ///   - totalTime: 视频总时长，单位秒
    private func updateTimeLabel(currentTime: Double, totalTime: Double) {
        let currentText = DYPlayerUtils.formatTime(seconds: currentTime)
        let totalText = DYPlayerUtils.formatTime(seconds: totalTime)
        timeLabel.text = "\(currentText)/\(totalText)"
    }
    
    /// 处理倍速按钮点击，控制倍速选择器的显示与隐藏
    @objc private func handleSpeedButtonTapped() {
        isSpeedSelectorVisible.toggle()
        speedSelectorContainerView.isHidden = !isSpeedSelectorVisible
        if isSpeedSelectorVisible {
            showControls(animated: true)
            cancelControlsAutoHide()
        } else {
            scheduleControlsAutoHide()
        }
    }

    private func updateSpeedButtonTitle() {
        let title = String(format: "%.2fx", currentSpeed)
        speedButton.setTitle(title, for: .normal)
    }
    
    /// 处理具体倍速选项点击，更新播放器播放倍速
    /// - Parameter sender: 被点击的倍速按钮
    @objc private func handleSpeedOptionTapped(_ sender: UIButton) {
        let index = sender.tag
        guard index >= 0, index < speedOptions.count else { return }
        let selectedSpeed = speedOptions[index]
        currentSpeed = selectedSpeed
        updateSpeedButtonTitle()
        isSpeedSelectorVisible = false
        speedSelectorContainerView.isHidden = true
        updatePlaybackConfiguration { configuration in
            configuration.playbackRate = currentSpeed
        }
        scheduleControlsAutoHide()
    }
    
    /// 处理长按手势，提供临时 2 倍速播放能力
    /// - Parameter gesture: 长按手势实例
    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        switch gesture.state {
        case .began, .changed:
            guard !gestureController.isInteracting else { return }
            if !isFastPlayingByLongPress {
                if player.state != .playing {
                    player.resume()
                }
                player.setPlaybackRate(2.0)
                isFastPlayingByLongPress = true
            }
            speedTipView.showSpeedView(tip: "2倍速")
        case .ended, .cancelled, .failed:
            player.setPlaybackRate(currentSpeed)
            isFastPlayingByLongPress = false
            speedTipView.hideSpeedView()
        default:
            break
        }
    }
}

extension FullscreenVideoViewController {
    /// 展示控制层，包括进度条、时间、倍速等控件
    /// - Parameter animated: 是否使用渐隐动画
    private func showControls(animated: Bool) {
        areControlsVisible = true
        controlsContainerView.isUserInteractionEnabled = true
        updateCenterPlayButtonForPlayerState(player.state)
        let animations = {
            self.controlsContainerView.alpha = 1.0
        }
        if animated {
            UIView.animate(withDuration: 0.25, animations: animations)
        } else {
            animations()
        }
    }
    
    /// 隐藏控制层，同时禁用交互
    /// - Parameter animated: 是否使用渐隐动画
    private func hideControls(animated: Bool) {
        areControlsVisible = false
        controlsContainerView.isUserInteractionEnabled = false
        centerPlayButton.isHidden = true
        let animations = {
            self.controlsContainerView.alpha = 0.0
        }
        if animated {
            UIView.animate(withDuration: 0.25, animations: animations)
        } else {
            animations()
        }
    }
    
    /// 取消控制层的自动隐藏定时器
    private func cancelControlsAutoHide() {
        controlsAutoHideTimer?.invalidate()
        controlsAutoHideTimer = nil
    }
    
    /// 重新开启控制层的自动隐藏定时器
    private func scheduleControlsAutoHide() {
        cancelControlsAutoHide()
        controlsAutoHideTimer = Timer.scheduledTimer(withTimeInterval: uiConfiguration.controlsAutoHide, repeats: false) { [weak self] _ in
            self?.hideControls(animated: true)
        }
    }
    
    /// 单击手势回调：在显示和隐藏控制层之间切换
    /// - Parameter gesture: 单击手势实例
    @objc private func handleSingleTap(_ gesture: UITapGestureRecognizer) {
        if areControlsVisible {
            hideControls(animated: true)
            cancelControlsAutoHide()
        } else {
            showControls(animated: true)
            scheduleControlsAutoHide()
        }
    }
    
    /// 双击手势回调：控制播放/暂停
    /// - Parameter gesture: 双击手势实例
    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        if player.state == .playing {
            player.pause()
        } else {
            player.resume()
        }
        showControls(animated: true)
        scheduleControlsAutoHide()
    }
    
    /// 中间播放按钮点击回调，切换播放/暂停状态
    @objc private func handleCenterPlayButtonTapped() {
        if player.state == .playing {
            player.pause()
        } else {
            player.resume()
        }
        showControls(animated: true)
        scheduleControlsAutoHide()
    }
    
    /// 根据当前播放器状态更新中间播放按钮的图标与显示状态
    /// - Parameter state: 播放器当前状态
    private func updateCenterPlayButtonForPlayerState(_ state: DYPlayerState) {
        switch state {
        case .playing:
            centerPlayButton.setImage(centerPlayPauseImage, for: .normal)
        default:
            centerPlayButton.setImage(centerPlayPlayImage, for: .normal)
        }
        centerPlayButton.isHidden = !areControlsVisible
    }
}

extension FullscreenVideoViewController: @preconcurrency DYVideoPlayerDelegate {
    /// 播放器状态变更回调
    /// - Parameters:
    ///   - player: 播放器实例
    ///   - state: 最新的播放器状态
    func player(_ player: DYVideoPlayerSession, didChangeState state: DYPlayerState) {
        switch state {
        case .playing:
            updateCenterPlayButtonForPlayerState(state)
            if areControlsVisible {
                scheduleControlsAutoHide()
            }
        case .paused:
            showControls(animated: true)
            cancelControlsAutoHide()
            updateCenterPlayButtonForPlayerState(state)
        case .finished:
            showControls(animated: true)
            cancelControlsAutoHide()
            updateCenterPlayButtonForPlayerState(state)
        case .idle, .preparing, .buffering:
            updateCenterPlayButtonForPlayerState(state)
        case .error(_):
            showControls(animated: true)
            cancelControlsAutoHide()
            updateCenterPlayButtonForPlayerState(state)
        }
    }
    
    /// 播放进度更新回调，驱动进度条与时间显示
    /// - Parameters:
    ///   - player: 播放器实例
    ///   - progress: 当前进度比值 0~1
    ///   - currentTime: 当前播放时间，单位秒
    ///   - totalTime: 总时长，单位秒
    func player(_ player: DYVideoPlayerSession, didUpdateProgress progress: Double, currentTime: Double, totalTime: Double) {
        if !isDraggingProgress {
            progressBar.updateProgress(to: CGFloat(progress))
            updateTimeLabel(currentTime: currentTime, totalTime: totalTime)
        }
    }
    
    /// 缓冲进度更新回调
    /// - Parameters:
    ///   - player: 播放器实例
    ///   - progress: 当前缓冲比值 0~1
    func player(_ player: DYVideoPlayerSession, didUpdateBuffer progress: Double) {
        progressBar.updateBuffer(to: CGFloat(progress))
    }
}

extension FullscreenVideoViewController: UIGestureRecognizerDelegate {
    /// 控制手势是否响应，避免穿透中间播放按钮
    /// - Parameters:
    ///   - gestureRecognizer: 当前手势识别器
    ///   - touch: 当前触摸事件
    /// - Returns: 是否允许该手势识别
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if touch.view === centerPlayButton || (touch.view?.isDescendant(of: centerPlayButton) ?? false) {
            return false
        }
        if touch.view === closeButton || (touch.view?.isDescendant(of: closeButton) ?? false) {
            return false
        }
        if touch.view === progressBar || (touch.view?.isDescendant(of: progressBar) ?? false) {
            return false
        }
        if touch.view === speedButton || (touch.view?.isDescendant(of: speedButton) ?? false) {
            return false
        }
        if touch.view === speedSelectorContainerView || (touch.view?.isDescendant(of: speedSelectorContainerView) ?? false) {
            return false
        }
        return true
    }
}

