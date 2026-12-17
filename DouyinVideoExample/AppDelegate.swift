//
//  AppDelegate.swift
//  DouyinVideoExample
//
//  Created by 华博-技术支撑 on 2025/12/10.
//

import UIKit
import AVFoundation
import os.log

@main
class AppDelegate: UIResponder, UIApplicationDelegate {

    /// 方向闸门：默认锁竖屏，仅全屏播放页打开横屏。
    /// 通过 `SceneDelegate` 注入给组合根，再向下传给全屏控制器（不新增单例）。
    let orientationGate = PlayerOrientationGate()

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        configureAudioSession()
        NetworkMonitor.shared.start()
        return true
    }

    /// App 级别方向声明：只有全屏播放页活跃时才允许横屏。
    /// 这是系统方向决策的唯一来源：全屏页只是挂在宿主 window 上的浮层子视图，
    /// 不在 VC 层级，系统问的是栈顶的首页控制器。
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        return orientationGate.supportedOrientations
    }

    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        return UISceneConfiguration(name: "Default Configuration", sessionRole: connectingSceneSession.role)
    }

    func application(_ application: UIApplication, didDiscardSceneSessions sceneSessions: Set<UISceneSession>) {
    }

    /// 配置全局音频会话，保证在静音模式下也能播放
    private func configureAudioSession() {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            AppLog.app.error("AudioSession configuration failed: \(String(describing: error), privacy: .public)")
        }
    }
}
