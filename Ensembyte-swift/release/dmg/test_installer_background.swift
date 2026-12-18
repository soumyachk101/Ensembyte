#!/usr/bin/env swift
/**
 * [INPUT]: প্যাকেজের TIFF, Finder-এর বিন্যাস আর ঐচ্ছিক প্রিভিউ।
 * [OUTPUT]: আকার, লুপের দুই বাঁক, তীরহীন কেন্দ্র, লেবেলহীন ছবি আর আইকনের জায়গা যাচাই করে।
 * [POS]: প্যাকেজ তৈরির আগে একই জ্যামিতিতে ১x আর ২x ছবি পরীক্ষা করে।
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import ImageIO

func require(_ ok: Bool, _ message: String) {
    if !ok {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(1)
    }
}

func brightness(_ color: NSColor) -> CGFloat {
    let rgb = color.usingColorSpace(.sRGB)!
    func linear(_ c: CGFloat) -> CGFloat {
        c < 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
}
let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let file = CommandLine.arguments.count > 1 ? URL(fileURLWithPath: CommandLine.arguments[1])
    : folder.appendingPathComponent("installer-background.tiff")
guard let tiff = CGImageSourceCreateWithURL(file as CFURL, nil) else {
    require(false, "Missing or unreadable TIFF")
    exit(1)
}
require(CGImageSourceGetCount(tiff) == 2, "Both TIFF scales are required")
let layout = try Data(contentsOf: folder.appendingPathComponent("installer-DS_Store.base64"))
let decoded = Data(base64Encoded: layout, options: .ignoreUnknownCharacters)
require(decoded?.range(of: Data("/Volumes/Ensembyte".utf8)) != nil, "Wrong volume alias")

for index in 0...1 {
    let scale = index + 1
    let bitmap = NSBitmapImageRep(cgImage: CGImageSourceCreateImageAtIndex(tiff, index, nil)!)
    require(bitmap.pixelsWide == 660 * scale && bitmap.pixelsHigh == 430 * scale, "Finder canvas size changed")
    func value(_ x: Int, _ y: Int) -> CGFloat {
        brightness(bitmap.colorAt(x: x * scale, y: y * scale)!)
    }
    for x in [42, 618] {
        for u in (x - 4)...(x + 4) {
            let pixels = (204...210).map { y in bitmap.colorAt(x: u * scale, y: y * scale)!.usingColorSpace(.sRGB)!.blueComponent }
            require(pixels.min()! > 0.14, "Found a dark seam in the loop")
        }
    }
    for x in [165, 495] {
        let field = (x - 58...x + 58).map { value($0, 290) }
        require(field.filter { $0 > 0.5 }.count < 12, "Remove the name plates under both icons")
    }
    require(value(330, 6) < 0.12 && abs(value(330, 6) - value(240, 6)) < 0.04, "Expected a continuous dark header")
    let heading = (24...80).flatMap { y in (215...445).map { x in value(x, y) } }
    require(heading.max()! > 0.68, "Heading lacks contrast")
    for y in 196...220 {
        let whitePixels = (300...360).filter { value($0, y) > 0.75 }
        require(whitePixels.count < 8, "Unexpected white arrow across the glass loop at \(scale)x")
    }
    if index == 1, CommandLine.arguments.count > 2 {
        let preview = NSBitmapImageRep(data: try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2])))!
        require(preview.pixelsWide == 1320 && preview.pixelsHigh == 740, "Wrong preview dimensions")
        for x in [165, 495] {
            let delta = (150...264).map { abs(brightness(preview.colorAt(x: x * 2, y: $0 * 2)!) - value(x, $0)) }
            require(delta.max()! > 0.15, "Missing preview icon at \(x)")
            for u in (x - 65)...(x + 65) {
                for y in 278...303 {
                    let sample = brightness(preview.colorAt(x: u * 2, y: y * 2)!)
                    require(abs(sample - value(u, y)) < 0.01, "Preview contains a baked-in filename")
                }
            }
        }
    }
}
print("Installer artwork checks passed")
