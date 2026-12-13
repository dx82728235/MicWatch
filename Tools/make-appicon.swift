import AppKit
import Foundation

// 生成 MicWatch 的 App 图标（.iconset 各尺寸 PNG）
//
// 设计要点：
// - macOS 风格的圆角方形底，带轻微渐变
// - 中心是麦克风轮廓（监听的对象）
// - 麦克风两侧是声波弧（与菜单栏波形图标呼应）
// - 用 CoreGraphics 矢量绘制，任意尺寸都清晰

let outputDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "./AppIcon.iconset"
let fm = FileManager.default
try? fm.createDirectory(atPath: outputDir, withIntermediateDirectories: true)

// ── 调色板 ────────────────────────────────────────────────
struct Palette {
    static func rgb(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> NSColor {
        NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
    }
    /// 背景渐变（深蓝紫 → 靛蓝），沉稳不抢眼
    static let bgTop = rgb(94, 92, 230)
    static let bgBottom = rgb(58, 54, 168)
    /// 麦克风主体：近白
    static let micBody = rgb(248, 248, 252)
    /// 声波：带透明度的白
    static let wave = rgb(255, 255, 255, 0.55)
    /// 高光弧
    static let shine = rgb(255, 255, 255, 0.22)
}

/// 画一张指定尺寸的图标
func drawIcon(size: CGFloat) -> NSImage {
    let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
        let s = rect.width  // 以边长为基准，所有尺寸等比
        let canvas = rect

        // ── 圆角方形底 ──
        // macOS Big Sur+ 的图标比例：内容占边长约 80%，四周留白
        let inset = s * 0.08
        let bodyRect = canvas.insetBy(dx: inset, dy: inset)
        let radius = bodyRect.width * 0.225

        let bgPath = NSBezierPath(roundedRect: bodyRect, xRadius: radius, yRadius: radius)
        let gradient = NSGradient(colors: [Palette.bgTop, Palette.bgBottom])!
        gradient.draw(in: bgPath, angle: -90)

        // ── 顶部高光（玻璃质感）──
        NSGraphicsContext.saveGraphicsState()
        bgPath.addClip()
        let shineRect = NSRect(x: bodyRect.minX, y: bodyRect.midY, width: bodyRect.width, height: bodyRect.height / 2)
        let shineGradient = NSGradient(colors: [Palette.shine, NSColor.clear])!
        shineGradient.draw(in: shineRect, angle: 90)
        NSGraphicsContext.restoreGraphicsState()

        // ── 麦克风 ──
        // 胶囊形的拾音头。
        //
        // 垂直居中：图形整体（拾音头 + 托架 + 底座）的包围盒中心
        // 必须落在 bodyRect 的垂直中线上。
        // 早期版本逐个部件手调偏移量（拾音头 +0.09h、底座 -0.10h），
        // 两者不对称导致图形重心偏上。
        // 这里改成：先按固定比例搭好图形，算出实际包围盒，再整体平移居中。
        let micW = bodyRect.width * 0.29
        let micH = bodyRect.height * 0.40

        // 各部件相对「拾音头底边」的相对位置（先以 0 为基准搭建）
        let cradleDrop = micW * 0.62 * 0.72      // 托架弧顶到拾音头底边的距离
        let stemDrop = bodyRect.height * 0.10    // 支柱长度

        // 目标：图形包围盒中心 == bodyRect 垂直中线
        // 图形顶 = micY + micH，图形底 = micY - cradleDrop - stemDrop
        // 中心 = micY + (micH - cradleDrop - stemDrop) / 2  ==  bodyRect.midY
        // 解出 micY
        let micY = bodyRect.midY - (micH - cradleDrop - stemDrop) / 2

        let micRect = NSRect(
            x: bodyRect.midX - micW / 2,
            y: micY,
            width: micW,
            height: micH
        )
        let micPath = NSBezierPath(roundedRect: micRect, xRadius: micW / 2, yRadius: micW / 2)
        Palette.micBody.setFill()
        micPath.fill()

        // 拾音头内部的横线（网罩质感），3 条
        Palette.bgBottom.withAlphaComponent(0.22).setStroke()
        for i in 0..<3 {
            let y = micRect.minY + micRect.height * (0.26 + Double(i) * 0.24)
            let line = NSBezierPath()
            line.move(to: NSPoint(x: micRect.minX + micW * 0.22, y: y))
            line.line(to: NSPoint(x: micRect.maxX - micW * 0.22, y: y))
            line.lineWidth = s * 0.014
            line.lineCapStyle = .round
            line.stroke()
        }

        // ── 麦克风下方的支架（U 形托架）──
        let cradleR = micW * 0.62
        let cradleRect = NSRect(
            x: bodyRect.midX - cradleR,
            y: micRect.minY - cradleR * 0.72,
            width: cradleR * 2,
            height: cradleR * 1.5
        )
        let cradle = NSBezierPath()
        cradle.appendArc(withCenter: NSPoint(x: cradleRect.midX, y: cradleRect.minY),
                          radius: cradleR, startAngle: 0, endAngle: 180)
        cradle.lineWidth = s * 0.045
        cradle.lineCapStyle = .round
        Palette.micBody.setStroke()
        cradle.stroke()

        // 竖直支柱
        let stem = NSBezierPath()
        stem.move(to: NSPoint(x: bodyRect.midX, y: cradleRect.minY))
        stem.line(to: NSPoint(x: bodyRect.midX, y: cradleRect.minY - stemDrop))
        stem.lineWidth = s * 0.045
        stem.lineCapStyle = .round
        stem.stroke()

        // 底座横线
        let base = NSBezierPath()
        let baseW = bodyRect.width * 0.22
        base.move(to: NSPoint(x: bodyRect.midX - baseW / 2, y: cradleRect.minY - stemDrop))
        base.line(to: NSPoint(x: bodyRect.midX + baseW / 2, y: cradleRect.minY - stemDrop))
        base.lineWidth = s * 0.045
        base.lineCapStyle = .round
        base.stroke()

        // ── 声波弧（左右各两道）──
        // 以**拾音头中心**为圆心，向左右水平方向张开，
        // 表达「正在监听周围的声音」。
        let waveOriginY = micRect.midY
        for side in [-1.0, 1.0] {
            for (idx, rFactor) in [0.235, 0.325].enumerated() {
                let radius = bodyRect.width * rFactor
                let alpha = idx == 0 ? 0.62 : 0.34
                let arc = NSBezierPath()
                // 圆心 = 拾音头中心；右侧取 320°..40°（向右张开），左侧镜像
                arc.appendArc(withCenter: NSPoint(x: bodyRect.midX, y: waveOriginY),
                              radius: radius,
                              startAngle: side < 0 ? 220 : 320,
                              endAngle: side < 0 ? 140 : 40,
                              clockwise: side < 0)
                arc.lineWidth = s * 0.034
                arc.lineCapStyle = .round
                Palette.wave.withAlphaComponent(alpha).setStroke()
                arc.stroke()
            }
        }

        return true
    }
    return image
}

// ── 导出各尺寸 PNG ────────────────────────────────────────
// macOS App 图标标准尺寸表
let variants: [(name: String, points: CGFloat, scale: Int)] = [
    ("icon_16x16",        16,  1),
    ("icon_16x16",        16,  2),
    ("icon_32x32",        32,  1),
    ("icon_32x32",        32,  2),
    ("icon_128x128",      128, 1),
    ("icon_128x128",      128, 2),
    ("icon_256x256",      256, 1),
    ("icon_256x256",      256, 2),
    ("icon_512x512",      512, 1),
    ("icon_512x512",      512, 2)
]

for variant in variants {
    let pixels = Int(variant.points * CGFloat(variant.scale))
    let image = drawIcon(size: CGFloat(pixels))

    guard let tiff = image.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff) else {
        print("生成失败：\(variant)")
        continue
    }
    let suffix = variant.scale > 1 ? "@\(variant.scale)x" : ""
    let filename = "\(variant.name)\(suffix).png"
    let path = (outputDir as NSString).appendingPathComponent(filename)

    guard let png = rep.representation(using: .png, properties: [:]) else { continue }
    try? png.write(to: URL(fileURLWithPath: path))
    print("  \(filename)  \(pixels)x\(pixels)")
}

print("图标集已生成：\(outputDir)")
