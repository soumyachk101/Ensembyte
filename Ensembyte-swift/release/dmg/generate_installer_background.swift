#!/usr/bin/env swift
/**
 * [INPUT]: Finder-এর স্থির বিন্যাস, AppKit আর ঐচ্ছিক অ্যাপ আইকন।
 * [OUTPUT]: তীরহীন লুপের ১x আর ২x ব্যাকগ্রাউন্ড এবং লেবেলহীন প্রিভিউ।
 * [POS]: DMG-র জন্য ছবি আঁকে। Finder আসল আইকন আর ফাইলের নাম বসায়।
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit

// MARK: - Finder
let canvasW: CGFloat = 660
let canvasH: CGFloat = 370
let exportBleed: CGFloat = 60
let appIconCenter = CGPoint(x: 165, y: 208)
let applicationsIconCenter = CGPoint(x: 495, y: 208)
let iconSize: CGFloat = 128

func ink(_ hex: Int, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat(hex >> 8 & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: alpha)
}
let outputStem = "installer-background"

guard CommandLine.arguments.count >= 2 else {
    FileHandle.standardError.write(Data("usage: generate_installer_background.swift <output-directory> [path/to/AppIcon.icns]\n".utf8))
    exit(64)
}
let outputDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

// MARK: - Artwork

func drawText(_ string: String, font: NSFont, color: NSColor, center: CGPoint, tracking: CGFloat = 0) {
    let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .kern: tracking]
    let text = NSAttributedString(string: string, attributes: attributes)
    let size = text.size()
    text.draw(at: CGPoint(x: center.x - size.width / 2, y: center.y - size.height / 2))
}

func gradient(_ colors: [NSColor]) -> CGGradient {
    CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors.map(\.cgColor) as CFArray, locations: nil)!
}

func glow(_ context: CGContext, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ color: NSColor) {
    context.saveGState()
    context.translateBy(x: x, y: y)
    context.scaleBy(x: w, y: h)
    context.drawRadialGradient(gradient([color, color.withAlphaComponent(0)]),
                               startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: 1, options: [])
    context.restoreGState()
}

// MARK: - Infinity

// প্রতিটি পৃষ্ঠের বাঁক অনুযায়ী স্টুডিওর আলোর প্রতিফলন বদলায়।
func drawLoop(_ context: CGContext) {
    let samples = 1300
    struct Section {
        let origin: CGPoint
        let normal: CGVector
        let width: CGFloat
        let twist: CGFloat
        func point(_ u: CGFloat) -> CGPoint {
            let amount = u * width
            return CGPoint(x: origin.x + normal.dx * amount, y: origin.y + normal.dy * amount)
        }
    }
    let sections: [Section] = (0...samples).map { index in
        let t = .pi + CGFloat(index) * 2 * .pi / CGFloat(samples)
        let x = 330 + 288 * sin(t)
        let y = 207 + 103 * sin(2 * t)
        let dx = 288 * cos(t)
        let dy = 206 * cos(2 * t)
        let length = hypot(dx, dy)
        let width = 8 + 9 * pow(abs(sin(t)), 1.5) + 5 * sin(2 * t)
        return Section(origin: CGPoint(x: x, y: y), normal: CGVector(dx: -dy / length, dy: dx / length),
                       width: width, twist: 0.55 * sin(3 * t + 0.8))
    }
    func strip(_ offset: CGFloat) -> CGPath {
        let path = CGMutablePath()
        path.move(to: sections[0].point(offset))
        for section in sections.dropFirst() { path.addLine(to: section.point(offset)) }
        path.closeSubpath()
        return path
    }
    context.saveGState()
    context.setLineCap(.round)
    context.setStrokeColor(ink(0x0c0914).cgColor)
    context.setShadow(offset: CGSize(width: 0, height: -6), blur: 14, color: ink(0x000000,0.85).cgColor)
    context.setLineWidth(15)
    context.addPath(strip(0))
    context.strokePath()
    context.restoreGState()

    // সরু আলোর রেখা আর পালিশ করা প্রান্ত।
    for i in 0...420 {
        let u = CGFloat(i) / 210 - 1
        let v = asin(u)
        func light(_ center: CGFloat, _ scale: CGFloat) -> CGFloat {
            let d = (v - center) * scale
            return exp(-d * d)
        }
        let rim = pow(abs(u), 12)
        let specular = 0.8 * light(-0.82, 18) + 0.25 * light(-0.65, 4.5) + 0.5 * light(0.37, 30)
        let edge = 0.8 * light(1.15, 16) + 0.8 * light(-1.34, 24)
        let tint = 0.62 * light(0.69, 3.5) + 0.74 * light(-1.05, 7)
        let soft = 0.16 * light(-0.34, 3)
        let intensity = specular + edge + 0.22 * rim
        let path = CGMutablePath()
        for (j, section) in sections.enumerated() {
            let skew = (1 - u * u) * section.twist
            let point = section.point(u + skew * 0.79)
            if j == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        path.closeSubpath()
        context.saveGState()
        context.addPath(path)
        context.setLineWidth(0.58)
        context.replacePathWithStrokedPath()
        context.clip()
        func metal(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ shine: CGFloat) -> NSColor {
            let l = (intensity + soft) * shine
            return NSColor(srgbRed: min(1, l + r * tint + 0.045),
                           green: min(1, l + g * tint + 0.027),
                           blue: min(1, l + b * tint + 0.118), alpha: 1)
        }
        let colors = [
            metal(0.16, 0.05, 0.4, 0.21), metal(0.54, 0.26, 1, 0.86), metal(0.32, 0.14, 0.86, 0.58),
            metal(0.11, 0.05, 0.25, 0.21), metal(0.38, 0.23, 0.91, 0.95), metal(0.52, 0.3, 1, 0.65),
            metal(0.3, 0.24, 0.8, 0.25), metal(0.25, 0.15, 0.72, 0.33), metal(0.31, 0.34, 0.97, 0.94),
            metal(0.08, 0.18, 0.64, 0.42), metal(0.23, 0.4, 0.82, 0.39), metal(0.5, 0.65, 1, 1.2),
            metal(0.12, 0.16, 0.45, 0.28)
        ]
        context.drawLinearGradient(gradient(colors), start: CGPoint(x: 20, y: 130), end: CGPoint(x: 642, y: 240),
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        context.restoreGState()
    }
}

func drawBackground(into context: CGContext) {
    let base = gradient([ink(0x18171f), ink(0x090810), ink(0x06050a), ink(0x0d0b15)])
    context.drawLinearGradient(base, start: .zero, end: CGPoint(x: 0, y: canvasH + exportBleed), options: [])
    glow(context, 155, 192, 230, 172, ink(0x5430bb, 0.38))
    glow(context, 515, 196, 216, 167, ink(0x233e84, 0.33))
    glow(context, 337, 330, 304, 88, ink(0x3d2363, 0.14))
    drawLoop(context)

    drawText("Install Ensembyte", font: .systemFont(ofSize: 28, weight: .semibold), color: ink(0xfaf9ff),
             center: CGPoint(x: 330, y: 42), tracking: -0.7)
    drawText("Drag the app to the Applications folder.", font: .systemFont(ofSize: 14, weight: .regular),
             color: ink(0xc3bed6), center: CGPoint(x: 330, y: 72), tracking: -0.08)
}

// MARK: - Export

func render(scale: CGFloat, height: CGFloat = canvasH, drawExtras: ((CGContext) -> Void)? = nil) -> NSBitmapImageRep {
    let pixelW = Int(canvasW * scale)
    let pixelH = Int(height * scale)
    guard let context = CGContext(
        data: nil, width: pixelW, height: pixelH, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { fatalError("Could not create bitmap context") }
    // Flip to top-left origin so layout constants read naturally
    context.translateBy(x: 0, y: CGFloat(pixelH))
    context.scaleBy(x: scale, y: -scale)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
    drawBackground(into: context)
    drawExtras?(context)
    NSGraphicsContext.current?.flushGraphics()
    NSGraphicsContext.restoreGraphicsState()
    guard let cgImage = context.makeImage() else { fatalError("Could not snapshot bitmap context") }
    let rep = NSBitmapImageRep(cgImage: cgImage)
    rep.size = NSSize(width: canvasW, height: height)
    return rep
}

func writePNG(_ rep: NSBitmapImageRep, to url: URL) throws {
    guard let data = rep.representation(using: .png, properties: [:]) else { fatalError("PNG encode failed") }
    try data.write(to: url)
}

// 1x + 2x background layers (combined into a hidpi TIFF by the caller)
try writePNG(render(scale: 1, height: canvasH + exportBleed), to: outputDir.appendingPathComponent("\(outputStem).png"))
try writePNG(render(scale: 2, height: canvasH + exportBleed), to: outputDir.appendingPathComponent("\(outputStem)@2x.png"))

// প্রিভিউতে কেবল আইকন দেখাও। ফাইলের নাম Finder-এর নিজস্ব।
func drawIcon(_ image: NSImage?, center: CGPoint) {
    let rect = CGRect(x: center.x - iconSize / 2, y: center.y - iconSize / 2, width: iconSize, height: iconSize)
    image?.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
}
let previewIconPath = CommandLine.arguments.dropFirst(2).first { $0.hasSuffix(".icns") }
let appIcon = previewIconPath.flatMap { NSImage(contentsOfFile: $0) }
    ?? NSImage(contentsOfFile: "/Applications/Ensembyte.app/Contents/Resources/AppIcon.icns")
    ?? NSWorkspace.shared.icon(forFile: "/Applications/Ensembyte.app")
let applicationsIcon = NSWorkspace.shared.icon(forFile: "/Applications")
let preview = render(scale: 2) { _ in
    drawIcon(appIcon, center: appIconCenter)
    drawIcon(applicationsIcon, center: applicationsIconCenter)
}
try writePNG(preview, to: outputDir.appendingPathComponent("preview-mock.png"))
print("Rendered installer background + preview into \(outputDir.path)")
