// 生成 App 图标。用法：
//   swift tools/make_icon.swift sheet <out.png>                 候选方案对比图
//   swift tools/make_icon.swift iconset <dir> <glyph> <color>   生成 .iconset
import AppKit
import SwiftUI

func hex(_ h: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((h >> 16) & 0xff) / 255, green: CGFloat((h >> 8) & 0xff) / 255,
            blue: CGFloat(h & 0xff) / 255, alpha: a)
}

struct Colorway { let top: UInt32; let bottom: UInt32; let ink: UInt32 }
let colorways: [String: Colorway] = [
    "indigo": Colorway(top: 0x8A96FF, bottom: 0x4B3FE6, ink: 0x4B3FE6),
    "coral": Colorway(top: 0xFF9D6E, bottom: 0xF23A5F, ink: 0xF23A5F),
    "teal": Colorway(top: 0x5ADBD0, bottom: 0x0B84D9, ink: 0x0B84D9),
    "graphite": Colorway(top: 0x4A4A4F, bottom: 0x1B1B1E, ink: 0x1B1B1E),
]
let glyphs = ["barslines", "docwave", "bean"]

/// 线条端头：方头（用户要求 logo 不要太圆润）
var lineCap: CGLineCap = .square

func stroke(_ ctx: CGContext, _ a: CGPoint, _ b: CGPoint, _ w: CGFloat, _ color: CGColor) {
    ctx.setStrokeColor(color); ctx.setLineWidth(w); ctx.setLineCap(lineCap)
    ctx.move(to: a); ctx.addLine(to: b); ctx.strokePath()
}

/// 竖条：中心 x，高度 h（含圆头），以 cy 为中线
func bar(_ ctx: CGContext, x: CGFloat, cy: CGFloat, h: CGFloat, w: CGFloat, _ color: CGColor) {
    stroke(ctx, CGPoint(x: x, y: cy - h / 2 + w / 2), CGPoint(x: x, y: cy + h / 2 - w / 2), w, color)
}

func drawGlyph(_ ctx: CGContext, _ glyph: String, ink: CGColor) {
    let white = CGColor(gray: 1, alpha: 1)
    let c: CGFloat = 412
    switch glyph {
    case "docwave": // 文档里是声波
        let doc = CGRect(x: c - 205, y: c - 250, width: 410, height: 500)
        ctx.addPath(Path(roundedRect: doc, cornerRadius: 84, style: .continuous).cgPath)
        ctx.setFillColor(white); ctx.fillPath()
        ctx.setShadow(offset: .zero, blur: 0, color: nil)
        let hs: [CGFloat] = [110, 230, 320, 190, 90]
        for (i, h) in hs.enumerated() { bar(ctx, x: c - 128 + CGFloat(i) * 64, cy: c, h: h, w: 38, ink) }
    case "bean": // 录音豆里是声波
        let pill = CGRect(x: c - 270, y: c - 140, width: 540, height: 280)
        ctx.addPath(Path(roundedRect: pill, cornerRadius: 140, style: .continuous).cgPath)
        ctx.setFillColor(white); ctx.fillPath()
        ctx.setShadow(offset: .zero, blur: 0, color: nil)
        let hs: [CGFloat] = [70, 130, 176, 112, 150, 84]
        for (i, h) in hs.enumerated() { bar(ctx, x: c - 165 + CGFloat(i) * 66, cy: c, h: h, w: 38, ink) }
    default: // 声波变成文字行
        let w: CGFloat = 60
        let xs: [CGFloat] = [196, 294, 392]
        let hs: [CGFloat] = [170, 350, 240]
        for (x, h) in zip(xs, hs) { bar(ctx, x: x, cy: c, h: h, w: w, white) }
        let ends: [CGFloat] = [628, 628, 556]
        for (i, e) in ends.enumerated() {
            let y = c - 104 + CGFloat(i) * 104
            stroke(ctx, CGPoint(x: 490, y: y), CGPoint(x: e, y: y), w, white)
        }
    }
}

/// 在 size×size 的位图里画一个完整图标（macOS 标准：1024 画布里 824 的圆角方块）
func drawIcon(_ ctx: CGContext, size S: CGFloat, glyph: String, cw: Colorway) {
    let k = S / 1024
    ctx.saveGState()
    ctx.translateBy(x: 0, y: S); ctx.scaleBy(x: k, y: -k) // 左上角为原点
    let plate = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = Path(roundedRect: plate, cornerRadius: 185.4, style: .continuous).cgPath

    ctx.saveGState() // 投影
    ctx.setShadow(offset: CGSize(width: 0, height: -10 * k), blur: 22 * k, color: CGColor(gray: 0, alpha: 0.28))
    ctx.addPath(shape); ctx.setFillColor(hex(cw.bottom)); ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState() // 底色渐变 + 高光
    ctx.addPath(shape); ctx.clip()
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let grad = CGGradient(colorsSpace: space, colors: [hex(cw.top), hex(cw.bottom)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(grad, start: CGPoint(x: 300, y: 100), end: CGPoint(x: 724, y: 924),
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    let glow = CGGradient(colorsSpace: space, colors: [CGColor(gray: 1, alpha: 0.30), CGColor(gray: 1, alpha: 0)] as CFArray,
                          locations: [0, 1])!
    ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 330, y: 150), startRadius: 0,
                           endCenter: CGPoint(x: 330, y: 150), endRadius: 620, options: [])
    ctx.addPath(shape); ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.22)); ctx.setLineWidth(6); ctx.strokePath()
    ctx.restoreGState()

    ctx.saveGState() // 图形
    ctx.translateBy(x: 100, y: 100)
    ctx.setShadow(offset: CGSize(width: 0, height: -8 * k), blur: 18 * k, color: hex(cw.bottom, 0.45))
    drawGlyph(ctx, glyph, ink: hex(cw.ink))
    ctx.restoreGState()
    ctx.restoreGState()
}

func bitmap(_ w: Int, _ h: Int, _ draw: (CGContext) -> Void) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let g = NSGraphicsContext(bitmapImageRep: rep)!
    draw(g.cgContext)
    return rep.representation(using: .png, properties: [:])!
}

let args = CommandLine.arguments
if args.count >= 3, args[1] == "sheet" {
    let names = ["indigo", "coral", "teal", "graphite"]
    let cell = 300
    let data = bitmap(cell * names.count, cell * glyphs.count) { ctx in
        ctx.setFillColor(CGColor(gray: 0.95, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: cell * names.count, height: cell * glyphs.count))
        for (r, g) in glyphs.enumerated() {
            for (c, n) in names.enumerated() {
                ctx.saveGState()
                ctx.translateBy(x: CGFloat(c * cell), y: CGFloat((glyphs.count - 1 - r) * cell))
                drawIcon(ctx, size: CGFloat(cell), glyph: g, cw: colorways[n]!)
                ctx.restoreGState()
            }
        }
    }
    try! data.write(to: URL(fileURLWithPath: args[2]))
} else if args.count >= 5, args[1] == "iconset" {
    let dir = URL(fileURLWithPath: args[2])
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let cw = colorways[args[4]]!
    for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128),
                       ("128x128@2x", 256), ("256x256", 256), ("256x256@2x", 512), ("512x512", 512),
                       ("512x512@2x", 1024)] {
        let data = bitmap(px, px) { drawIcon($0, size: CGFloat(px), glyph: args[3], cw: cw) }
        try! data.write(to: dir.appendingPathComponent("icon_\(name).png"))
    }
} else {
    print("usage: make_icon.swift sheet <out.png> | iconset <dir> <glyph> <color>")
}
