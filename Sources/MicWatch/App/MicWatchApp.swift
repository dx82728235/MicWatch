import SwiftUI
import AppKit
import UserNotifications

@main
struct MicWatchApp: App {
    @StateObject private var state = AppState()
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            MenuPanelView()
                .environmentObject(state)
        } label: {
            MenuBarIconView(state: state.menuBarIconState)
        }
        .menuBarExtraStyle(.window)
    }
}

/// 负责应用级行为：菜单栏图标点击后展开面板、通知点击后打开房间。
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleNotificationResponse(_:)),
            name: .micWatchOpenRoom,
            object: nil
        )

        // 广播启动信号。此时 NSApplication 已完成 launch，
        // SwiftUI 场景与 MenuBarExtra 状态栏项都已建立，才可以安全地启动 WebView。
        NotificationCenter.default.post(name: .micWatchDidLaunch, object: nil)
    }

    /// 点击通知 → 打开对应房间
    @objc private func handleNotificationResponse(_ notification: Notification) {
        guard let roomId = notification.userInfo?["roomId"] as? String else { return }
        guard let url = URL(string: "https://live.douyin.com/\(roomId)") else { return }
        NSWorkspace.shared.open(url)
    }

    /// App 在前台时也展示横幅通知
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    /// 通知被点击
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        if let roomId = userInfo["roomId"] as? String {
            NotificationCenter.default.post(
                name: .micWatchOpenRoom,
                object: nil,
                userInfo: ["roomId": roomId]
            )
        }
        completionHandler()
    }
}

extension Notification.Name {
    static let micWatchOpenRoom = Notification.Name("com.micwatch.openRoom")
    /// NSApplication 完成 launch 后广播
    static let micWatchDidLaunch = Notification.Name("com.micwatch.didLaunch")
}
