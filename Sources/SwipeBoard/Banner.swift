import AppKit
import CoreImage
import SwipeCore

/// README 顶部和 GitHub 社交预览用的横幅：左边名字、一句介绍、几个标签，右边一张带滑动轨迹的键盘。
/// 1280×640 pt（GitHub 社交预览建议的尺寸），按 2 倍像素画。由 `scripts/update-images.sh` 调用。
///
/// 键盘按方案 A（docs/design/ui-mockups-2026-11-28.html）的毛玻璃合成：背后几团彩色光，键盘底是把背景虚化
/// （28 pt）、饱和度 ×1.7、再盖主题的半透明深色，按键本身是半透明的，透出下面的颜色。
enum Banner {
    static let size = CGSize(width: 1280, height: 640)
    static let scale: CGFloat = 2

    static func render(path: String, chinese: Bool) -> Int32 {
        // 键盘：英文版滑 keyboard，中文版滑 nihao 并显示系统候选（和 README 配图一样）。轨迹按滑动中的样子画，不填底色。
        setenv("SNAP_LIVE_TRAIL", "1", 1)
        if chinese, !CommandLine.arguments.contains("--fake-system") { CommandLine.arguments.append("--fake-system") }
        var glass: (tint: NSColor, border: NSColor, borderWidth: CGFloat, radiusUnits: CGFloat)?
        guard let keyboard = Snapshot.keyboardImage(word: chinese ? "nihao" : "keyboard", chinese: chinese, width: 1200,
                                                    background: false, style: { glass = $0 }),
              let kbImage = keyboard.cgImage, let glass else { return 1 }

        let kbWidth: CGFloat = 620
        let kbHeight = kbWidth * CGFloat(kbImage.height) / CGFloat(kbImage.width)
        let kbRect = CGRect(x: size.width - kbWidth - 70, y: (size.height - kbHeight) / 2, width: kbWidth, height: kbHeight)
        let unit = kbWidth / (KeyboardLayout.width + 2 * KeyboardView.paddingUnits)
        let radius = glass.radiusUnits * unit

        guard let background = drawImage({ ctx in drawBackground(ctx, keyboard: kbRect) }),
              let blurred = frosted(background) else { return 1 }

        guard let banner = drawImage({ ctx in
            ctx.draw(background, in: CGRect(origin: .zero, size: size))
            let panel = CGPath(roundedRect: kbRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
            // 投影：先画一块实心的板子带投影，毛玻璃盖在上面。
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -20), blur: 60, color: NSColor.black.withAlphaComponent(0.5).cgColor)
            ctx.addPath(panel)
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.fillPath()
            ctx.restoreGState()
            // 毛玻璃：虚化后的背景 + 主题的半透明深色。
            ctx.saveGState()
            ctx.addPath(panel)
            ctx.clip()
            ctx.draw(blurred, in: CGRect(origin: .zero, size: size))
            ctx.setFillColor(glass.tint.cgColor)
            ctx.fill(kbRect)
            ctx.restoreGState()
            ctx.saveGState()
            ctx.addPath(CGPath(roundedRect: kbRect.insetBy(dx: 0.5, dy: 0.5), cornerWidth: radius, cornerHeight: radius, transform: nil))
            ctx.setStrokeColor(glass.border.cgColor)
            ctx.setLineWidth(max(1, glass.borderWidth))
            ctx.strokePath()
            ctx.restoreGState()
            // 按键（半透明）和候选、轨迹。
            ctx.interpolationQuality = .high
            ctx.draw(kbImage, in: kbRect)
            drawText(chinese: chinese)
        }) else { return 1 }

        let rep = NSBitmapImageRep(cgImage: banner)
        rep.size = size
        guard let png = rep.representation(using: .png, properties: [:]) else { return 1 }
        do { try png.write(to: URL(fileURLWithPath: path)) } catch { print(error); return 1 }
        print("已写入 \(path)")
        return 0
    }

    /// 在 1280×640 pt、2 倍像素的画布上画，坐标原点在左下角。
    private static func drawImage(_ body: (CGContext) -> Void) -> CGImage? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        guard let g = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.current = g
        body(g.cgContext)
        g.flushGraphics()
        return rep.cgImage
    }

    /// 背景：深蓝到近黑的斜向渐变，几团彩色光（系统蓝、紫、粉橙）大半落在键盘后面，让毛玻璃透出颜色。
    private static func drawBackground(_ ctx: CGContext, keyboard k: CGRect) {
        NSGradient(colors: [NSColor(srgbRed: 0.09, green: 0.10, blue: 0.20, alpha: 1),
                            NSColor(srgbRed: 0.03, green: 0.035, blue: 0.07, alpha: 1)])?
            .draw(in: CGRect(origin: .zero, size: size), angle: -35)
        let blobs: [(CGPoint, CGFloat, NSColor)] = [
            (CGPoint(x: k.minX + 90, y: k.maxY - 30), 250, NSColor(srgbRed: 10 / 255, green: 132 / 255, blue: 1, alpha: 0.95)),
            (CGPoint(x: k.maxX - 70, y: k.minY + 80), 240, NSColor(srgbRed: 191 / 255, green: 90 / 255, blue: 242 / 255, alpha: 0.85)),
            (CGPoint(x: k.midX + 90, y: k.maxY + 10), 170, NSColor(srgbRed: 1, green: 120 / 255, blue: 90 / 255, alpha: 0.8)),
            (CGPoint(x: k.minX + 40, y: k.minY - 20), 150, NSColor(srgbRed: 48 / 255, green: 209 / 255, blue: 200 / 255, alpha: 0.55)),
            (CGPoint(x: 120, y: 80), 260, NSColor(srgbRed: 10 / 255, green: 132 / 255, blue: 1, alpha: 0.18)),
        ]
        for (c, r, color) in blobs {
            NSGradient(colors: [color, color.withAlphaComponent(0)])?
                .draw(fromCenter: c, radius: 0, toCenter: c, radius: r, options: [])
        }
    }

    /// 方案 A 的毛玻璃：虚化 28 pt、饱和度 ×1.7（CSS 的 blur(28px) saturate(170%)）。
    private static func frosted(_ image: CGImage) -> CGImage? {
        let input = CIImage(cgImage: image)
        let blurred = input.clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 28 * scale])
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.7])
            .cropped(to: input.extent)
        return CIContext().createCGImage(blurred, from: input.extent)
    }

    private static func drawText(chinese: Bool) {
        let left: CGFloat = 80
        let title = NSAttributedString(string: "SwipeBoard", attributes: [
            .font: NSFont.systemFont(ofSize: 82, weight: .heavy), .foregroundColor: NSColor.white, .kern: -1.5])
        let tagline = NSAttributedString(
            string: chinese ? "Mac 接电视，\n坐在沙发上滑动打字" : "Swipe typing for a Mac\non the TV, from the sofa",
            attributes: [.font: NSFont.systemFont(ofSize: 32, weight: .medium),
                         .foregroundColor: NSColor(white: 1, alpha: 0.72),
                         .paragraphStyle: { let p = NSMutableParagraphStyle(); p.lineSpacing = 6; return p }()])
        let chips = chinese ? ["滑动输入", "中英文", "大屏模式"] : ["Swipe typing", "English · 中文", "Big-screen mode"]

        let titleSize = title.size()
        let tagSize = tagline.boundingRect(with: CGSize(width: 560, height: 400), options: [.usesLineFragmentOrigin]).size
        let chipHeight: CGFloat = 40
        let blockHeight = titleSize.height + 18 + tagSize.height + 34 + chipHeight
        var y = (size.height + blockHeight) / 2   // 从上往下排（坐标原点在左下角）
        y -= titleSize.height
        title.draw(at: CGPoint(x: left - 3, y: y))
        y -= 18 + tagSize.height
        tagline.draw(with: CGRect(x: left, y: y, width: 560, height: tagSize.height), options: [.usesLineFragmentOrigin])
        y -= 34 + chipHeight
        var x = left
        for chip in chips {
            let str = NSAttributedString(string: chip, attributes: [
                .font: NSFont.systemFont(ofSize: 18, weight: .semibold), .foregroundColor: NSColor(white: 1, alpha: 0.9)])
            let s = str.size()
            let r = CGRect(x: x, y: y, width: s.width + 30, height: chipHeight)
            NSColor(white: 1, alpha: 0.1).setFill()
            NSBezierPath(roundedRect: r, xRadius: chipHeight / 2, yRadius: chipHeight / 2).fill()
            NSColor(white: 1, alpha: 0.18).setStroke()
            let border = NSBezierPath(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), xRadius: chipHeight / 2, yRadius: chipHeight / 2)
            border.lineWidth = 1
            border.stroke()
            str.draw(at: CGPoint(x: r.minX + 15, y: r.midY - s.height / 2))
            x = r.maxX + 10
        }
    }
}
