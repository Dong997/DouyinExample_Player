import UIKit

/// 全屏方向闸门
///
/// "当前 App 允许哪些屏幕方向"的唯一真相来源：
/// - 默认锁竖屏：首页、详情页等所有常规页面不可旋转（用户看不到整个 App 跟着转）
/// - 全屏播放页在 `viewWillAppear` 打开全向（不含倒置），退出时**先**复位再 dismiss
///
/// 由 `AppDelegate.application(_:supportedInterfaceOrientationsFor:)` 读取；
/// 全屏页自身也会声明方向，iOS 16+ 以页面声明为准，两者取交集可覆盖全部系统版本。
///
/// 只在主线程访问（UIKit 的方向查询都在主线程发起）。
final class PlayerOrientationGate {

    private(set) var isFullscreenActive = false

    /// 当前允许的方向：全屏中为全向（不含倒置），否则锁竖屏
    var supportedOrientations: UIInterfaceOrientationMask {
        isFullscreenActive ? .allButUpsideDown : .portrait
    }

    func enterFullscreen() {
        isFullscreenActive = true
    }

    func exitFullscreen() {
        isFullscreenActive = false
    }
}
