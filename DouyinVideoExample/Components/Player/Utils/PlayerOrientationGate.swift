import UIKit

/// 全屏方向闸门
///
/// "当前 App 允许哪些屏幕方向"的唯一真相来源：
/// - 默认锁竖屏：首页、详情页等所有常规页面不可旋转（用户看不到整个 App 跟着转）
/// - 全屏播放页挂到宿主 window 后打开全向（强制横屏时只给横向），退出时**先**复位再收窗
///
/// 由 `AppDelegate.application(_:supportedInterfaceOrientationsFor:)` 读取，是系统方向决策的
/// 唯一来源；全屏页只是挂在宿主 window 上的浮层子视图，不在 VC 层级，不参与方向声明。
///
/// 只在主线程访问（UIKit 的方向查询都在主线程发起）。
final class PlayerOrientationGate {

    private(set) var isFullscreenActive = false

    /// 全屏期间允许的方向。
    /// - 跟随设备（默认）：`.allButUpsideDown`
    /// - 强制横屏：`.landscape`
    private(set) var fullscreenOrientations: UIInterfaceOrientationMask = .allButUpsideDown

    /// 当前允许的方向：全屏中取全屏方向，否则锁竖屏
    var supportedOrientations: UIInterfaceOrientationMask {
        isFullscreenActive ? fullscreenOrientations : .portrait
    }

    /// 进入全屏并声明本页允许的方向
    /// - Parameter orientationMask: 全屏页允许的方向，默认跟随设备（不含倒置）
    func enterFullscreen(orientationMask: UIInterfaceOrientationMask = .allButUpsideDown) {
        fullscreenOrientations = orientationMask
        isFullscreenActive = true
    }

    func exitFullscreen() {
        isFullscreenActive = false
        fullscreenOrientations = .allButUpsideDown
    }
}
