import SwiftUI
import AppKit

/// DESIGN-UI.md §1 的设计令牌。
enum Theme {
    /// 面板固定宽度（DESIGN-UI.md §3）
    static let panelWidth: CGFloat = 344

    /// 语义色映射。颜色身份全 App 保持一致，不因场景变化。
    enum Palette {
        static var danger: Color { Color(nsColor: .systemRed) }
        static var warning: Color { Color(nsColor: .systemOrange) }
        static var info: Color { Color(nsColor: .systemBlue) }
        static var success: Color { Color(nsColor: .systemGreen) }
    }
}

/// 菜单栏图标状态（DESIGN-UI.md §2）
enum MenuBarIconState {
    /// 未连接
    case disconnected
    /// 监听中
    case listening
    /// 已触发
    case triggered
    /// 字幕降级
    case degraded
    /// 已静音
    case muted

    /// 形状 + 颜色双通道编码，不依赖颜色单一维度。
    var color: NSColor {
        switch self {
        case .disconnected: return .secondaryLabelColor
        case .listening: return .labelColor
        case .triggered: return .systemRed
        case .degraded: return .systemOrange
        case .muted: return .tertiaryLabelColor
        }
    }

    /// 是否为平齐短条（未连接）
    var isFlat: Bool { self == .disconnected }
    /// 是否显示右上角实心角标
    var showsBadge: Bool { self == .triggered }
    /// 是否显示底部虚线
    var showsDashedBaseline: Bool { self == .degraded }
    /// 是否显示斜杠（静音）
    var showsSlash: Bool { self == .muted }

    /// 四根竖条的相对高度系数
    var barHeights: [CGFloat] {
        isFlat ? [0.22, 0.22, 0.22, 0.22] : [0.45, 0.75, 1.0, 0.58]
    }
}

/// 菜单栏波形图标。
///
/// 用 `NSImage` + `NSBezierPath` 绘制而非 SwiftUI `Canvas`：
/// `MenuBarExtra` 的 label 走的是 AppKit 模板图渲染管线，
/// 只有能转成 `NSImage` 的视图才会正常出现在菜单栏里，
/// `Canvas` 渲染的内容在菜单栏中不可见。
enum MenuBarIcon {
    /// 图标边长（pt）
    static let size: CGFloat = 18

    /// 生成菜单栏图标
    ///
    /// 「未连接」「监听中」用**模板图**（isTemplate = true），
    /// 跟随系统深浅色与高对比度模式；「已触发」「字幕降级」用**彩色图**，
    /// 以红色 / 琥珀色传达状态。形状差异在两种情况下都存在，不依赖颜色单独承载信息。
    static func image(for state: MenuBarIconState) -> NSImage {
        let usesColor = state.showsBadge || state.showsDashedBaseline
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            draw(state: state, in: rect, usesColor: usesColor)
            return true
        }
        image.isTemplate = !usesColor
        return image
    }
    private static func draw(state: MenuBarIconState, in rect: NSRect, usesColor: Bool) {
        let barWidth: CGFloat = 2.4
        let spacing: CGFloat = 2.2
        let heights = state.barHeights
        let maxHeight = rect.height * 0.78

        let totalWidth = barWidth * CGFloat(heights.count) + spacing * CGFloat(heights.count - 1)
        let startX = (rect.width - totalWidth) / 2

        let barColor: NSColor = usesColor ? state.color : .black
        barColor.setFill()
        for (index, factor) in heights.enumerated() {
            let h = max(maxHeight * factor, barWidth)
            let x = startX + CGFloat(index) * (barWidth + spacing)
            let barRect = NSRect(x: x, y: (rect.height - h) / 2, width: barWidth, height: h)
            NSBezierPath(roundedRect: barRect, xRadius: barWidth / 2, yRadius: barWidth / 2).fill()
        }

        // 右上角实心角标（已触发）
        if state.showsBadge {
            let radius = rect.height * 0.17
            let center = NSPoint(x: rect.width - radius * 0.7, y: rect.height - radius * 0.7)
            state.color.setFill()
            NSBezierPath(ovalIn: NSRect(
                x: center.x - radius,
                y: center.y - radius,
                width: radius * 2,
                height: radius * 2
            )).fill()
        }

        // 底部虚线（字幕降级）
        if state.showsDashedBaseline {
            let y = rect.height - 1.4
            state.color.setFill()
            var x = rect.width * 0.12
            while x < rect.width * 0.88 {
                NSRect(x: x, y: y, width: 1.6, height: 1.2).fill()
                x += 3.4
            }
        }

        // 斜杠（静音）：横跨整个图标，明确表示「不通知」
        if state.showsSlash {
            let path = NSBezierPath()
            path.move(to: NSPoint(x: rect.width * 0.16, y: rect.height * 0.14))
            path.line(to: NSPoint(x: rect.width * 0.84, y: rect.height * 0.86))
            path.lineWidth = 1.8
            path.lineCapStyle = .round
            NSColor.secondaryLabelColor.setStroke()
            path.stroke()
        }
    }
}

/// SwiftUI 包装。菜单栏 label 用 `Image(nsImage:)`。
struct MenuBarIconView: View {
    let state: MenuBarIconState

    var body: some View {
        Image(nsImage: MenuBarIcon.image(for: state))
    }
}
