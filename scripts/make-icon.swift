#!/usr/bin/env swift
// Draws the Mac Audio Sync app icon and writes an .icns.
// Usage: swift scripts/make-icon.swift <out.icns>

import AppKit
import CoreGraphics

let arguments = CommandLine.arguments
guard arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: swift make-icon.swift <out.icns>\n".utf8))
    exit(2)
}
let outputURL = URL(fileURLWithPath: arguments[1])

func color(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

/// Draws the icon into a `size`×`size` context. Geometry is authored on a 1024 grid (y up).
func drawIcon(in ctx: CGContext, size: CGFloat) {
    let s = size / 1024
    ctx.scaleBy(x: s, y: s)

    // macOS icon grid: an 824-pt rounded square centred on the 1024 canvas.
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    let tilePath = CGPath(roundedRect: tile, cornerWidth: 185, cornerHeight: 185, transform: nil)

    // Drop shadow under the tile.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: color(0x000000, alpha: 0.35))
    ctx.addPath(tilePath)
    ctx.setFillColor(color(0x2A2F8F))
    ctx.fillPath()
    ctx.restoreGState()

    // Deep blue → purple background.
    ctx.saveGState()
    ctx.addPath(tilePath)
    ctx.clip()
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let background = CGGradient(colorsSpace: space,
                                colors: [color(0x1C3FD1), color(0x3A2BC4), color(0x7A2BD6)] as CFArray,
                                locations: [0, 0.5, 1])!
    ctx.drawLinearGradient(background, start: CGPoint(x: 180, y: 924), end: CGPoint(x: 844, y: 100), options: [])
    // Soft top highlight.
    let glow = CGGradient(colorsSpace: space,
                          colors: [color(0xFFFFFF, alpha: 0.22), color(0xFFFFFF, alpha: 0)] as CFArray,
                          locations: [0, 1])!
    ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 512, y: 980), startRadius: 0,
                           endCenter: CGPoint(x: 512, y: 980), endRadius: 620, options: [])
    ctx.restoreGState()

    // Two speakers.
    let cabinetWidth: CGFloat = 196, cabinetHeight: CGFloat = 300
    let cabinetY: CGFloat = 214
    for centerX in [CGFloat(372), 652] {
        let cabinet = CGRect(x: centerX - cabinetWidth / 2, y: cabinetY, width: cabinetWidth, height: cabinetHeight)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 18, color: color(0x10093D, alpha: 0.45))
        ctx.addPath(CGPath(roundedRect: cabinet, cornerWidth: 44, cornerHeight: 44, transform: nil))
        ctx.setFillColor(color(0xFFFFFF, alpha: 0.96))
        ctx.fillPath()
        ctx.restoreGState()

        // Woofer: dark cone with a light dust cap; tweeter above it.
        let woofer = CGPoint(x: centerX, y: cabinetY + 106)
        fillCircle(ctx, center: woofer, radius: 66, color: color(0x3B2C9E))
        fillCircle(ctx, center: woofer, radius: 50, color: color(0x5A47C9))
        fillCircle(ctx, center: woofer, radius: 18, color: color(0xFFFFFF, alpha: 0.9))
        let tweeter = CGPoint(x: centerX, y: cabinetY + 236)
        fillCircle(ctx, center: tweeter, radius: 30, color: color(0x3B2C9E))
        fillCircle(ctx, center: tweeter, radius: 11, color: color(0xFFFFFF, alpha: 0.9))
    }

    // Shared sound waves rising above both speakers: they play as one.
    let waveCenter = CGPoint(x: 512, y: 520)
    let waves: [(radius: CGFloat, alpha: CGFloat)] = [(118, 1.0), (206, 0.82), (294, 0.62)]
    ctx.setLineCap(.round)
    ctx.setLineWidth(42)
    for wave in waves {
        let sweep: CGFloat = .pi * 0.26
        ctx.addArc(center: waveCenter, radius: wave.radius, startAngle: .pi / 2 - sweep, endAngle: .pi / 2 + sweep,
                   clockwise: false)
        ctx.setStrokeColor(color(0xFFFFFF, alpha: wave.alpha))
        ctx.strokePath()
    }
}

func fillCircle(_ ctx: CGContext, center: CGPoint, radius: CGFloat, color: CGColor) {
    ctx.setFillColor(color)
    ctx.fillEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
}

func renderPNG(pixels: Int) -> Data {
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0),
          let graphics = NSGraphicsContext(bitmapImageRep: rep) else {
        fatalError("cannot create a \(pixels) px bitmap")
    }
    let ctx = graphics.cgContext
    ctx.clear(CGRect(x: 0, y: 0, width: pixels, height: pixels))
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high
    drawIcon(in: ctx, size: CGFloat(pixels))
    guard let png = rep.representation(using: .png, properties: [:]) else { fatalError("PNG encoding failed") }
    return png
}

let fileManager = FileManager.default
let workDir = fileManager.temporaryDirectory.appendingPathComponent("MacAudioSyncIcon-\(UUID().uuidString)")
let iconset = workDir.appendingPathComponent("AppIcon.iconset")
do {
    try fileManager.createDirectory(at: iconset, withIntermediateDirectories: true)
    defer { try? fileManager.removeItem(at: workDir) }

    for points in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
            let name = scale == 1 ? "icon_\(points)x\(points).png" : "icon_\(points)x\(points)@2x.png"
            try renderPNG(pixels: points * scale).write(to: iconset.appendingPathComponent(name))
        }
    }

    try fileManager.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let iconutil = Process()
    iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    iconutil.arguments = ["-c", "icns", iconset.path, "-o", outputURL.path]
    try iconutil.run()
    iconutil.waitUntilExit()
    guard iconutil.terminationStatus == 0 else {
        FileHandle.standardError.write(Data("iconutil failed with status \(iconutil.terminationStatus)\n".utf8))
        exit(1)
    }
    print("Wrote \(outputURL.path)")
} catch {
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(1)
}
