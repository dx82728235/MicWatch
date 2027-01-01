import Foundation
import UserNotifications
import AppKit

protocol SpeakingNotifier {
    var channel: Notifier.Channel { get }
    @discardableResult func requestAuthorization() async -> Bool
    func notifySpeaking(nickname: String, roomTitle: String, roomId: String, unverified: Bool)
}

/// 通知发送器（双通道）。
///
/// **为什么是双通道**：`UNUserNotificationCenter` 要求 App 有开发者签名才能授权。
/// ad-hoc 签名（TeamIdentifier=not set）的 App 调用 `requestAuthorization`
/// 会直接返回 `UNErrorDomain Code=1`，系统通知完全不可用。
/// 因此这里保留系统通知为主通道，同时准备一条零权限依赖的自绘通道兜底，
/// 保证「他开口了」这件事**永远能传达到用户**。
///
/// 通道选择：
/// - 授权成功 → 用系统通知（可自定义样式、支持专注模式）
/// - 授权失败 → 用自绘通知窗口（点击仍可跳转房间）
///
/// 通知内容严格遵循 DESIGN-UI.md §6：
/// - 标题：`昵称 开始说话`
/// - 副行：`房间名 · 语音房`
/// - **不携带字幕内容**
final class Notifier: SpeakingNotifier {
    /// 通知中心。
    ///
    /// 必须**惰性获取**：`UNUserNotificationCenter.current()` 在没有 bundle identifier
    /// 的进程里（如 XCTest 命令行宿主）会触发系统断言而崩溃。
    /// 之前在 `init` 里急切创建，导致只要构造 `AppState`（连带 `Notifier`）
    /// 就会崩，单元测试完全无法运行。
    private lazy var center: UNUserNotificationCenter = UNUserNotificationCenter.current()

    /// 系统通知是否可用
    private(set) var systemChannelAvailable = false

    /// 当前进程是否有 bundle identifier。
    ///
    /// 没有的话（例如 XCTest 命令行宿主）调用 `UNUserNotificationCenter.current()`
    /// 会触发系统断言直接崩溃，因此必须提前判断并跳过系统通知通道。
    private var hasAppIdentity: Bool {
        Bundle.main.bundleIdentifier != nil
    }

    /// 当前实际使用的通道，供 UI 展示
    enum Channel: Equatable {
        /// 系统通知
        case system
        /// 自绘浮层
        case fallback
    }

    private(set) var channel: Channel = .fallback

    /// 请求通知权限并决定通道。
    /// - Returns: 是否可以使用系统通知
    @discardableResult
    func requestAuthorization() async -> Bool {
        guard hasAppIdentity else {
            systemChannelAvailable = false
            channel = .fallback
            Log.shared.info("notifier.noAppIdentity", ["channel": "fallback"])
            return false
        }
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound])
            systemChannelAvailable = granted
            channel = granted ? .system : .fallback
            Log.shared.info("notifier.auth", ["granted": granted, "channel": channel == .system ? "system" : "fallback"])
            return granted
        } catch {
            systemChannelAvailable = false
            channel = .fallback
            Log.shared.warn("notifier.auth.failed", [
                "error": error.localizedDescription,
                "fallback": true
            ])
            return false
        }
    }

    /// 发送「某人开始说话」通知。
    /// - Parameters:
    ///   - nickname: 说话人昵称
    ///   - roomTitle: 房间标题
    ///   - roomId: 房间号，用于点击通知后跳转
    ///   - unverified: true 表示字幕不可用，只确认到上麦
    func notifySpeaking(nickname: String, roomTitle: String, roomId: String, unverified: Bool) {
        let title = unverified ? "\(nickname) 已上麦（未确认出声）" : "\(nickname) 开始说话"
        let subtitle = "\(roomTitle) · 语音房"
        let message = unverified ? "房间字幕当前不可用，无法判断是否在说话" : nil

        if systemChannelAvailable && hasAppIdentity {
            sendSystemNotification(
                title: title,
                subtitle: subtitle,
                message: message,
                roomId: roomId
            )
        } else {
            sendFallbackNotification(
                title: title,
                subtitle: subtitle,
                message: message,
                unverified: unverified,
                roomId: roomId
            )
        }
    }

    // MARK: - 系统通知通道

    private func sendSystemNotification(title: String, subtitle: String, message: String?, roomId: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.subtitle = subtitle
        if let message {
            content.body = message
        }
        content.sound = .default
        content.userInfo = ["roomId": roomId]

        // 毫秒级唯一 id，同一秒内多条通知不会互相覆盖
        let identifier = "speak-\(roomId)-\(Int(Date().timeIntervalSince1970 * 1000))"
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)

        center.add(request) { error in
            if let error {
                Log.shared.error("notifier.add.failed", ["error": error.localizedDescription])
            }
        }
    }

    // MARK: - 自绘浮层通道

    private func sendFallbackNotification(
        title: String,
        subtitle: String,
        message: String?,
        unverified: Bool,
        roomId: String
    ) {
        NotificationPresenter.shared.show(
            title: title,
            subtitle: subtitle,
            message: message,
            style: unverified ? .unverified : .speaking
        ) { [weak self] in
            guard let url = URL(string: "https://live.douyin.com/\(roomId)") else { return }
            NSWorkspace.shared.open(url)
            _ = self
        }
        Log.shared.info("notifier.fallback.shown", ["unverified": unverified])
    }
}
