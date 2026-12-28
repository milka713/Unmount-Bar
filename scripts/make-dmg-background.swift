// Draws the disk image window's background: a soft arrow from the app to
// Applications, light enough for both Finder themes.
//
//   swift scripts/make-dmg-background.swift Resources/dmg-background.png
//
// Positions match scripts/dmg-settings.py. Writes OUT.png and OUT@2x.png;
// package-release.sh joins them into one HiDPI TIFF for Finder.

import AppKit

let width: CGFloat = 540, height: CGFloat = 200
/// Icon centres, counted from the top left as Finder does.
let appX: CGFloat = 145, appsX: CGFloat = 395, iconY: CGFloat = 132

func draw(in ctx: CGContext) {
    let y = height - iconY
    let from = appX + 64 + 28, to = appsX - 64 - 28
    ctx.setStrokeColor(CGColor(red: 0.52, green: 0.55, blue: 0.62, alpha: 0.9))
    ctx.setLineWidth(3.5)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.setLineDash(phase: 0, lengths: [0.1, 10])
    ctx.move(to: CGPoint(x: from, y: y))
    ctx.addLine(to: CGPoint(x: to - 14, y: y))
    ctx.strokePath()
    ctx.setLineDash(phase: 0, lengths: [])
    ctx.move(to: CGPoint(x: to - 12, y: y + 12))
    ctx.addLine(to: CGPoint(x: to, y: y))
    ctx.addLine(to: CGPoint(x: to - 12, y: y - 12))
    ctx.strokePath()
}

func png(scale: CGFloat, to url: URL) throws {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width * scale), pixelsHigh: Int(height * scale),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0)!.retagging(with: .sRGB)!
    rep.size = NSSize(width: width, height: height)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    // The context already maps the rep's size in points onto its pixels.
    draw(in: NSGraphicsContext.current!.cgContext)
    NSGraphicsContext.restoreGraphicsState()
    try rep.representation(using: .png, properties: [:])!.write(to: url)
}

guard let out = CommandLine.arguments.dropFirst().first else {
    print("usage: make-dmg-background.swift OUT.png")
    exit(2)
}
let url = URL(fileURLWithPath: out)
try png(scale: 1, to: url)
let retina = url.deletingLastPathComponent()
    .appendingPathComponent(url.deletingPathExtension().lastPathComponent + "@2x.png")
try png(scale: 2, to: retina)
