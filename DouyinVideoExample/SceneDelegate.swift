import UIKit

class SceneDelegate: UIResponder, UIWindowSceneDelegate {

    var window: UIWindow?
    var appCoordinator: AppCoordinator?

    @MainActor
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = (scene as? UIWindowScene) else { return }

        let window = UIWindow(windowScene: windowScene)
        let nav = DYOrientationNavigationController()
        nav.isNavigationBarHidden = true

        // 播放器模块配置的唯一注入点：缓存容量 / 下载超时 / 代理端口 / 预加载窗口与并发 /
        // 重试次数与退避 / 准备超时。后续可在这里换成远端下发或 AB 实验的配置。
        var playerKitConfiguration = PlayerKitConfiguration.default
        playerKitConfiguration.ui.forceLandscapeFullscreen = true

        // 方向闸门由 AppDelegate 持有（App 级方向声明的读取方），此处注入给组合根
        let orientationGate = (UIApplication.shared.delegate as? AppDelegate)?.orientationGate ?? PlayerOrientationGate()

        let coordinator = AppCoordinator(
            navigationController: nav,
            configuration: playerKitConfiguration,
            orientationGate: orientationGate
        )
        appCoordinator = coordinator
        coordinator.start()

        window.rootViewController = nav
        self.window = window
        window.makeKeyAndVisible()
    }

    func sceneDidDisconnect(_ scene: UIScene) {
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
    }

    func sceneWillResignActive(_ scene: UIScene) {
    }

    func sceneWillEnterForeground(_ scene: UIScene) {
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
    }
}
