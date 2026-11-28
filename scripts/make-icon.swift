// 生成 App 图标：浅色底、白色键帽（S）、一道蓝色滑动轨迹从键帽后面斜着穿过，两头各一个圆点。
// 2026-11-28 用户从四个方向里选定（方案 B1）。按 macOS 图标网格画：1024 画布，内容 824×824、圆角 185，带投影。
// 用法：swift scripts/make-icon.swift <输出文件夹>   生成 AppIcon.iconset/ 下各尺寸，再用 iconutil 打包（见 scripts/make-icon.sh）。
import AppKit

func rgb(_ r: Int, _ g: Int, _ b: Int, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: a)
}

func smooth(_ pts: [CGPoint]) -> CGPath {
    let p = CGMutablePath()
    p.move(to: pts[0])
    for i in 1..<(pts.count - 1) {
        p.addQuadCurve(to: CGPoint(x: (pts[i].x + pts[i + 1].x) / 2, y: (pts[i].y + pts[i + 1].y) / 2), control: pts[i])
    }
    p.addLine(to: pts.last!)
    return p
}

/// 在 1024 的坐标里画（原点左下）。
func drawIcon(_ ctx: CGContext) {
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)
    ctx.saveGState()
    shadow(ctx, offset: CGSize(width: 0, height: -10), blur: 24, color: NSColor(white: 0, alpha: 0.35).cgColor)
    ctx.addPath(shape); ctx.setFillColor(NSColor.black.cgColor); ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(shape); ctx.clip()
    NSGradient(colors: [rgb(244, 246, 250), rgb(206, 212, 224)])!.draw(in: body, angle: -90)
    // 轨迹（在键帽后面）。
    let blue = rgb(10, 132, 255)
    let t = [CGPoint(x: 190, y: 300), CGPoint(x: 360, y: 330), CGPoint(x: 660, y: 700), CGPoint(x: 830, y: 740)]
    ctx.saveGState()
    shadow(ctx, offset: .zero, blur: 80, color: rgb(10, 132, 255, 0.45).cgColor)
    ctx.addPath(smooth(t)); ctx.setLineWidth(50); ctx.setLineCap(.round); ctx.setLineJoin(.round)
    ctx.setStrokeColor(blue.cgColor); ctx.strokePath()
    ctx.restoreGState()
    ctx.setFillColor(blue.cgColor)
    for p in [t[0], t[3]] { ctx.fillEllipse(in: CGRect(x: p.x - 40, y: p.y - 40, width: 80, height: 80)) }
    // 键帽。
    let key = CGRect(x: 312, y: 332, width: 400, height: 400)
    ctx.saveGState()
    shadow(ctx, offset: CGSize(width: 0, height: -20), blur: 44, color: NSColor(white: 0, alpha: 0.25).cgColor)
    ctx.addPath(CGPath(roundedRect: key, cornerWidth: 92, cornerHeight: 92, transform: nil))
    ctx.setFillColor(NSColor.white.cgColor); ctx.fillPath()
    ctx.restoreGState()
    let s = NSAttributedString(string: "S", attributes: [.font: NSFont.systemFont(ofSize: 280, weight: .semibold),
                                                         .foregroundColor: rgb(29, 29, 31)])
    let sz = s.size()
    s.draw(at: CGPoint(x: key.midX - sz.width / 2, y: key.midY - sz.height / 2 + 4))
    ctx.restoreGState()
}

func render(pixels: Int, to url: URL) {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    let k = CGFloat(pixels) / 1024
    ctx.scaleBy(x: k, y: k)
    shadowScale = k
    drawIcon(ctx)
    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: url)
}

/// 投影和模糊半径按设备像素算，不跟着 scaleBy 缩放：画小尺寸时按比例缩小（画法里写的是 1024 下的值）。
var shadowScale: CGFloat = 1
func shadow(_ ctx: CGContext, offset: CGSize, blur: CGFloat, color: CGColor) {
    ctx.setShadow(offset: CGSize(width: offset.width * shadowScale, height: offset.height * shadowScale), blur: blur * shadowScale, color: color)
}

let out = URL(fileURLWithPath: CommandLine.arguments[1])
let set = out.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    render(pixels: base, to: set.appendingPathComponent("icon_\(base)x\(base).png"))
    render(pixels: base * 2, to: set.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
render(pixels: 1024, to: out.appendingPathComponent("icon-1024.png"))
print("已生成 \(set.path)")
