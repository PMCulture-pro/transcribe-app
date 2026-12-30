// make_icon.swift — рисует иконку Transcribe Dictation и собирает AppIcon.icns.
//
// Смысл рисунка: звуковая волна переходит в текстовый курсор (голос → текст).
// Нужен только при изменении иконки; при обычной сборке берётся готовый AppIcon.icns.
//
// Использование: swift dictation/Icon/make_icon.swift dictation/Icon/AppIcon.icns

import AppKit

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

/// Рисует иконку в квадрате px × px (координаты — в сетке 1024, как в шаблоне Apple).
func render(_ px: Int) -> Data {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let k = CGFloat(px) / 1024
    ctx.scaleBy(x: k, y: k)

    // Плитка 824 × 824 с полями под тень.
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = CGPath(roundedRect: tile, cornerWidth: 186, cornerHeight: 186, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10 * k), blur: 24 * k, color: color(0x000000, 0.35))
    ctx.addPath(shape)
    ctx.setFillColor(color(0x0B4F6C))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()
    let gradient = CGGradient(colorsSpace: space, colors: [color(0x22B3A6), color(0x0A4A68)] as CFArray,
                              locations: [0, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    ctx.restoreGState()

    func bar(_ x: CGFloat, _ height: CGFloat, _ width: CGFloat, _ fill: CGColor) {
        let r = CGRect(x: x - width / 2, y: 512 - height / 2, width: width, height: height)
        ctx.addPath(CGPath(roundedRect: r, cornerWidth: width / 2, cornerHeight: width / 2, transform: nil))
        ctx.setFillColor(fill)
        ctx.fillPath()
    }

    // Волна.
    let white = color(0xFFFFFF)
    for (i, h) in [180, 440, 300, 150].enumerated() {
        bar(262 + CGFloat(i) * 112, CGFloat(h), 66, white)
    }

    // Текстовый курсор: стойка с засечками.
    let amber = color(0xFFC94D)
    bar(748, 440, 48, amber)
    for y in [512 - 220 + 24, 512 + 220 - 24] as [CGFloat] {
        let r = CGRect(x: 748 - 66, y: y - 24, width: 132, height: 48)
        ctx.addPath(CGPath(roundedRect: r, cornerWidth: 24, cornerHeight: 24, transform: nil))
        ctx.setFillColor(amber)
        ctx.fillPath()
    }

    return NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!
}

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("Использование: swift make_icon.swift <куда.icns>\n".utf8))
    exit(2)
}
let fm = FileManager.default
let work = fm.temporaryDirectory.appendingPathComponent("transcribe-icon-\(UUID().uuidString)")
let set = work.appendingPathComponent("AppIcon.iconset")
try fm.createDirectory(at: set, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: work) }
for size in [16, 32, 128, 256, 512] {
    try render(size).write(to: set.appendingPathComponent("icon_\(size)x\(size).png"))
    try render(size * 2).write(to: set.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", set.path, "-o", CommandLine.arguments[1]]
try p.run()
p.waitUntilExit()
print(p.terminationStatus == 0 ? "✓ \(CommandLine.arguments[1])" : "✗ iconutil: \(p.terminationStatus)")
