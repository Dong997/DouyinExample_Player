import UIKit

/// 通用布局度量工具。
/// 统一计算安全区以及播放器浮层控件的动态位置。
enum DYLayoutMetrics {

    struct FloatingButtonLayout {
        let leading: CGFloat
        let top: CGFloat
        let size: CGFloat
    }

    static func fullscreenCloseButtonLayout(
        for viewController: UIViewController,
        horizontalMargin: CGFloat = 16,
        verticalMargin: CGFloat = 16,
        buttonSize: CGFloat = 32
    ) -> FloatingButtonLayout {
        // 全屏页的状态栏是隐藏的，四周只需让开安全区：
        // safeAreaInsets.top 本身已经包含（可见时的）状态栏高度，
        // 再额外叠加 statusBarManager 的 frame 会在隐藏状态栏后仍留一条状态栏高度的空档。
        let safeAreaInsets = viewController.view?.safeAreaInsets ?? .zero

        return FloatingButtonLayout(
            leading: safeAreaInsets.left + horizontalMargin,
            top: safeAreaInsets.top + verticalMargin,
            size: buttonSize
        )
    }
}
