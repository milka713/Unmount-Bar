// Draws the app icon: the eject symbol, and nothing else, on a plain tile.
//
//   swift scripts/make-icon.swift Resources/AppIcon.icns
//   swift scripts/make-icon.swift --png preview.png        (one 1024 px PNG)
//   add --style kraft for the cardboard variant (default: gray, the
//   brushed aluminium of macOS's own utilities)
//
// Drawn in code, so the icon can be changed with a diff and rebuilt
// without design tools. The menu bar glyph (MenuBarIcon.swift) is the same
// eject symbol.

import AppKit

let size: CGFloat = 1024
let space = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: space, components: [r, g, b, a])!
}

func gray(_ w: CGFloat, _ a: CGFloat = 1) -> CGColor { color(w, w, w, a) }

func gradient(_ stops: [(CGColor, CGFloat)]) -> CGGradient {
    CGGradient(colorsSpace: space, colors: stops.map(\.0) as CFArray, locations: stops.map(\.1))!
}

func roundedTriangle(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, radius: CGFloat) -> CGPath {
    let p = CGMutablePath()
    let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
    p.move(to: mid)
    p.addArc(tangent1End: b, tangent2End: c, radius: radius)
    p.addArc(tangent1End: c, tangent2End: a, radius: radius)
    p.addArc(tangent1End: a, tangent2End: b, radius: radius)
    p.closeSubpath()
    return p
}

struct Style {
    /// The tile, bottom to top.
    var tile: [(CGColor, CGFloat)]
    var shadow: CGColor
    /// The symbol, bottom to top.
    var ink: [(CGColor, CGFloat)]
    /// The light edge pressed under the symbol.
    var emboss: CGColor
    var rim: CGColor
    /// Fine fibres in the tile, for cardboard.
    var fibres: CGColor?
}

let styles: [String: Style] = [
    "gray": Style(tile: [(gray(0.74), 0), (gray(0.88), 0.55), (gray(0.96), 1)],
                  shadow: gray(0, 0.28),
                  ink: [(gray(0.13), 0), (gray(0.30), 1)],
                  emboss: gray(1, 0.75), rim: gray(1, 0.55), fibres: nil),
    "kraft": Style(tile: [(color(0.66, 0.50, 0.33), 0), (color(0.76, 0.60, 0.42), 0.6), (color(0.81, 0.66, 0.48), 1)],
                   shadow: color(0.20, 0.12, 0.04, 0.32),
                   ink: [(color(0.25, 0.16, 0.09), 0), (color(0.36, 0.24, 0.14), 1)],
                   emboss: color(0.95, 0.85, 0.70, 0.55), rim: color(1, 0.93, 0.82, 0.35),
                   fibres: color(0.42, 0.29, 0.16, 0.09)),
]

var style = styles["gray"]!

func draw(in ctx: CGContext) {
    // macOS icon grid: an 824 pt squircle centred in the 1024 canvas.
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    let tilePath = CGPath(roundedRect: tile, cornerWidth: 185, cornerHeight: 185, transform: nil)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: style.shadow)
    ctx.addPath(tilePath)
    ctx.setFillColor(style.tile[0].0)
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(tilePath)
    ctx.clip()
    ctx.drawLinearGradient(gradient(style.tile), start: CGPoint(x: 512, y: tile.minY),
                           end: CGPoint(x: 512, y: tile.maxY), options: [])
    if let fibres = style.fibres {
        // Short random strokes, the same every run.
        var seed: UInt64 = 0x5EED
        func next() -> CGFloat {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return CGFloat(seed >> 33) / CGFloat(1 << 31)
        }
        ctx.setStrokeColor(fibres)
        ctx.setLineCap(.round)
        for _ in 0..<2600 {
            let x = tile.minX + next() * tile.width, y = tile.minY + next() * tile.height
            let length = 4 + next() * 14, angle = next() * .pi
            ctx.setLineWidth(0.8 + next() * 1.2)
            ctx.move(to: CGPoint(x: x, y: y))
            ctx.addLine(to: CGPoint(x: x + cos(angle) * length, y: y + sin(angle) * length))
            ctx.strokePath()
        }
    }
    ctx.restoreGState()

    // The eject symbol: a triangle over a bar, in the proportions of
    // SF Symbols' eject.fill.
    let symbol = CGMutablePath()
    symbol.addPath(roundedTriangle(CGPoint(x: 512, y: 742), CGPoint(x: 712, y: 474), CGPoint(x: 312, y: 474), radius: 38))
    symbol.addPath(CGPath(roundedRect: CGRect(x: 312, y: 318, width: 400, height: 96),
                          cornerWidth: 34, cornerHeight: 34, transform: nil))

    // Pressed into the tile: a light edge below, as on embossed metal.
    ctx.saveGState()
    ctx.translateBy(x: 0, y: -5)
    ctx.addPath(symbol)
    ctx.setFillColor(style.emboss)
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(symbol)
    ctx.clip()
    ctx.drawLinearGradient(gradient(style.ink), start: CGPoint(x: 512, y: 318), end: CGPoint(x: 512, y: 742), options: [])
    ctx.restoreGState()

    // A thin light rim around the tile.
    ctx.addPath(CGPath(roundedRect: tile.insetBy(dx: 1.5, dy: 1.5), cornerWidth: 184, cornerHeight: 184, transform: nil))
    ctx.setStrokeColor(style.rim)
    ctx.setLineWidth(3)
    ctx.strokePath()
}

func png(pixels: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0)!.retagging(with: .sRGB)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.scaleBy(x: CGFloat(pixels) / size, y: CGFloat(pixels) / size)
    draw(in: ctx)
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

var args = Array(CommandLine.arguments.dropFirst())
if let i = args.firstIndex(of: "--style"), i + 1 < args.count {
    guard let chosen = styles[args[i + 1]] else {
        print("styles: \(styles.keys.sorted().joined(separator: ", "))")
        exit(2)
    }
    style = chosen
    args.removeSubrange(i...(i + 1))
}
if args.first == "--png", let out = args.dropFirst().first {
    try png(pixels: 1024).write(to: URL(fileURLWithPath: out))
    exit(0)
}
guard let out = args.first else {
    print("usage: make-icon.swift OUT.icns | --png OUT.png")
    exit(2)
}
let iconset = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("UnmountBar-\(getpid()).iconset")
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try png(pixels: base).write(to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    try png(pixels: base * 2).write(to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", out]
try p.run()
p.waitUntilExit()
try? FileManager.default.removeItem(at: iconset)
exit(p.terminationStatus)
