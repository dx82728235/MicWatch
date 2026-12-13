import Cocoa
import SwiftUI

/// 自绘通知窗口。
///
/// 存在的原因：`UNUserNotificationCenter` 要求 App 有**开发者签名**才能授权。
/// ad-hoc 签名（TeamIdentifier=not set）的 App 调用 `requestAuthorization`
/// 会直接返回 `UNErrorDomain Code=1`，系统通知完全不可用。
///
/// 所以这里做一条零权限依赖的降级通道：
/// - `.nonactivatingPanel`：点击不激活 App，不打断当前工作
/// - `.statusBar` 层级：浮在普通窗口之上
/// - `orderFrontRegardless`：即使 App 不是前台也能显示
///
/// 样式严格对齐 DESIGN-UI.md §6.1 的系统通知稿。
final class NotificationPresenter {
    static let shared = NotificationPresenter()

    private var panel: NSPanel?
    private var dismissTimer: Timer?
    private var clickHandler: (() -> Void)?

    private init() {}

    /// 显示一条通知
    /// - Parameters:
    ///   - title: 主标题
    ///   - subtitle: 副标题（房间名）
    ///   - message: 说明文字（降级模式下用）
    ///   - style: 视觉风格
    ///   - onClick: 点击时执行
    func show(
        title: String,
        subtitle: String,
        message: String? = nil,
        style: NotificationStyle,
        onClick: (() -> Void)? = nil
    ) {
        DispatchQueue.main.async {
            self.dismissTimer?.invalidate()
            self.clickHandler = onClick

            let contentView = NotificationContentView(
                title: title,
                subtitle: subtitle,
                message: message,
                style: style,
                onClick: { [weak self] in
                    self?.clickHandler?()
                    self?.dismiss()
                }
            )

            let hosting = NSHostingView(rootView: contentView)
            hosting.frame = NSRect(x: 0, y: 0, width: 340, height: 0)
            hosting.layout()
            let height = hosting.fittingSize.height
            hosting.frame = NSRect(x: 0, y: 0, width: 340, height: height)

            let panel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 340, height: height),
                styleMask: [.nonactivatingPanel, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            panel.contentView = hosting
            panel.isFloatingPanel = true
            panel.level = .statusBar
            panel.hidesOnDeactivate = false
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.hasShadow = true
            panel.alphaValue = 0
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            panel.ignoresMouseEvents = false

            // 右上角，避开菜单栏与 Dock
            if let screen = NSScreen.main {
                let visible = screen.visibleFrame
                let origin = NSPoint(
                    x: visible.maxX - 340 - 12,
                    y: visible.maxY - height - 12
                )
                panel.setFrameOrigin(origin)
            }

            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                panel.animator().alphaValue = 1
            }

            self.panel = panel

            // 5 秒后自动消失（与系统通知横幅接近）
            self.dismissTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: false) { [weak self] _ in
                self?.dismiss()
            }
        }
    }

    /// 收起当前通知
    func dismiss() {
        dismissTimer?.invalidate()
        dismissTimer = nil
        guard let panel else { return }
        self.panel = nil
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            panel.animator().alphaValue = 0
        } completionHandler: {
            panel.orderOut(nil)
        }
    }
}

/// 通知视觉风格
enum NotificationStyle {
    /// 主通知：他开始说话了
    case speaking
    /// 降级通知：只确认到上麦
    case unverified

    var accentColor: Color {
        switch self {
        case .speaking: return Color(nsColor: .systemRed)
        case .unverified: return Color(nsColor: .systemOrange)
        }
    }

    var iconName: String {
        switch self {
        case .speaking: return "mic.fill"
        case .unverified: return "exclamationmark.triangle.fill"
        }
    }
}

/// 通知内容视图（严格对齐 DESIGN-UI.md §6.1）
struct NotificationContentView: View {
    let title: String
    let subtitle: String
    let message: String?
    let style: NotificationStyle
    let onClick: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(style.accentColor.opacity(0.15))
                RoundedRectangle(cornerRadius: 8)
                    .stroke(style.accentColor, lineWidth: 0.5)
                Image(systemName: style.iconName)
                    .font(.system(size: 15))
                    .foregroundColor(style.accentColor)
            }
            .frame(width: 34, height: 34)

            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.primary)

                if let message {
                    Text(message)
                        .font(.system(size: 12))
                        .foregroundColor(style.accentColor)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 2)
                }

                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .padding(.top, message == nil ? 2 : 5)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text("现在")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(nsColor: .windowBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color(nsColor: .separatorColor), lineWidth: 0.5)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onClick)
    }
}
