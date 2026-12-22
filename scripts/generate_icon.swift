#!/usr/bin/env swift
import CoreGraphics
import Foundation
import ImageIO

// Draws Benson's icon and writes every file made from it. Run it from the repo root:
//
//     swift scripts/generate_icon.swift
//
// The icon is flat rings spreading from the tip of a white pointer. At 32 px and below it has fewer
// rings and a bigger pointer, so it stays clear. Mac files keep the usual margin and shadow around the
// icon; Windows and Linux files fill the whole square.

/// Everything is drawn on a 1024-point square with (0, 0) at the top left.
struct Artwork {
    let tip: CGFloat
    /// From the outside in, each circle around the tip.
    let rings: [(radius: CGFloat, color: UInt32)]
    let pointer: [CGPoint]
    let pointerOutline: CGFloat

    static let regular = Artwork(
        tip: 384,
        rings: [(880, 0x0552D6), (690, 0x0F74F5), (515, 0x3A9BFF), (355, 0x7CC2FF), (205, 0xCBE8FF)],
        pointer: [CGPoint(x: 384, y: 384), CGPoint(x: 824, y: 542.4), CGPoint(x: 628.2, y: 628.2), CGPoint(x: 542.4, y: 824)],
        pointerOutline: 50
    )
    static let small = Artwork(
        tip: 330,
        rings: [(840, 0x0A60E6), (590, 0x2A90FF), (345, 0x70BBFF)],
        pointer: [CGPoint(x: 330, y: 330), CGPoint(x: 870, y: 524.4), CGPoint(x: 629.7, y: 629.7), CGPoint(x: 524.4, y: 870)],
        pointerOutline: 64
    )
}

let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

/// A square with continuous corners, like the system's own icons.
let tile: CGPath = {
    let path = CGMutablePath()
    path.move(to: CGPoint(x: 671.8, y: 0))
    let curves: [[CGFloat]] = [
        [773.21, 0, 823.92, 0, 878.5, 17.26], [938.1, 38.95, 985.05, 85.9, 1006.74, 145.5],
        [1024, 200.08, 1024, 250.79, 1024, 352.2], [1024, 671.8],
        [1024, 773.21, 1024, 823.92, 1006.74, 878.5], [985.05, 938.1, 938.1, 985.05, 878.5, 1006.74],
        [823.92, 1024, 773.21, 1024, 671.8, 1024], [352.2, 1024],
        [250.79, 1024, 200.08, 1024, 145.5, 1006.74], [85.9, 985.05, 38.95, 938.1, 17.26, 878.5],
        [0, 823.92, 0, 773.21, 0, 671.8], [0, 352.2],
        [0, 250.79, 0, 200.08, 17.26, 145.5], [38.95, 85.9, 85.9, 38.95, 145.5, 17.26],
        [200.08, 0, 250.79, 0, 352.2, 0]
    ]
    for c in curves {
        if c.count == 2 {
            path.addLine(to: CGPoint(x: c[0], y: c[1]))
        } else {
            path.addCurve(to: CGPoint(x: c[4], y: c[5]), control1: CGPoint(x: c[0], y: c[1]), control2: CGPoint(x: c[2], y: c[3]))
        }
    }
    path.closeSubpath()
    return path
}()

func draw(_ art: Artwork, in context: CGContext, pixelsPerPoint: CGFloat) {
    context.saveGState()
    context.addPath(tile)
    context.clip()
    context.setFillColor(color(0x033FB0))
    context.fill(CGRect(x: 0, y: 0, width: 1024, height: 1024))
    for ring in art.rings {
        context.setFillColor(color(ring.color))
        context.fillEllipse(in: CGRect(x: art.tip - ring.radius, y: art.tip - ring.radius, width: ring.radius * 2, height: ring.radius * 2))
    }

    context.saveGState()
    // Shadows are measured in pixels and never flipped.
    context.setShadow(offset: CGSize(width: 0, height: -14 * pixelsPerPoint), blur: 36 * pixelsPerPoint, color: color(0x003A9E, alpha: 0.38))
    // One layer, so the outline casts no shadow on the pointer itself.
    context.beginTransparencyLayer(auxiliaryInfo: nil)
    context.addLines(between: art.pointer)
    context.closePath()
    context.setFillColor(color(0xFFFFFF))
    context.setStrokeColor(color(0xFFFFFF))
    context.setLineWidth(art.pointerOutline)
    context.setLineJoin(.round)
    context.drawPath(using: .fillStroke)
    context.endTransparencyLayer()
    context.restoreGState()

    // A fine light edge, brightest at the top.
    context.addPath(tile)
    context.setLineWidth(10)
    context.replacePathWithStrokedPath()
    context.clip()
    let edge = CGGradient(
        colorsSpace: sRGB,
        colors: [color(0xFFFFFF, alpha: 0.6), color(0xFFFFFF, alpha: 0.1), color(0xFFFFFF, alpha: 0.16)] as CFArray,
        locations: [0, 0.45, 1]
    )!
    context.drawLinearGradient(edge, start: .zero, end: CGPoint(x: 0, y: 1024), options: [])
    context.restoreGState()
}

func png(size: Int, macMargin: Bool) -> Data {
    let context = CGContext(
        data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
        space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    var scale = CGFloat(size) / 1024
    context.translateBy(x: 0, y: CGFloat(size))
    context.scaleBy(x: scale, y: -scale)
    let art = size <= 32 ? Artwork.small : Artwork.regular
    if macMargin {
        context.setShadow(offset: CGSize(width: 0, height: -12 * scale), blur: 28 * scale, color: color(0x000000, alpha: 0.3))
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        context.translateBy(x: 100, y: 100)
        context.scaleBy(x: 0.8047, y: 0.8047)
        scale *= 0.8047
        draw(art, in: context, pixelsPerPoint: scale)
        context.endTransparencyLayer()
    } else {
        draw(art, in: context, pixelsPerPoint: scale)
    }

    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    precondition(CGImageDestinationFinalize(destination), "The image could not be written as a PNG")
    return data as Data
}

func bytes<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value) { Data($0) } }

/// A Mac icon file: one PNG per size, 16 to 1024 px.
func icns() -> Data {
    let images: [(String, Int)] = [
        ("icp4", 16), ("icp5", 32), ("icp6", 64), ("ic07", 128), ("ic08", 256), ("ic09", 512),
        ("ic10", 1024), ("ic11", 32), ("ic12", 64), ("ic13", 256), ("ic14", 512)
    ]
    var body = Data()
    for (type, size) in images {
        let image = png(size: size, macMargin: true)
        body += Data(type.utf8) + bytes(UInt32(image.count + 8).bigEndian) + image
    }
    return Data("icns".utf8) + bytes(UInt32(body.count + 8).bigEndian) + body
}

/// A Windows icon file: one PNG per size.
func ico() -> Data {
    let sizes = [16, 24, 32, 48, 64, 128, 256]
    var header = bytes(UInt16(0).littleEndian) + bytes(UInt16(1).littleEndian) + bytes(UInt16(sizes.count).littleEndian)
    var body = Data()
    for size in sizes {
        let image = png(size: size, macMargin: false)
        let side = UInt8(size == 256 ? 0 : size)
        header += Data([side, side, 0, 0]) + bytes(UInt16(1).littleEndian) + bytes(UInt16(32).littleEndian)
        header += bytes(UInt32(image.count).littleEndian) + bytes(UInt32(6 + 16 * sizes.count + body.count).littleEndian)
        body += image
    }
    return header + body
}

let files: [(path: String, data: Data)] = [
    ("Resources/AppIcon.icns", icns()),
    ("docs/icon.png", png(size: 512, macMargin: true)),
    ("windows/resources/AppIcon.ico", ico()),
    ("windows/docs/icon.png", png(size: 512, macMargin: false)),
    ("linux/resources/icon.png", png(size: 512, macMargin: false)),
    ("linux/resources/tray.png", png(size: 32, macMargin: false))
]
for file in files {
    let url = URL(fileURLWithPath: file.path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try file.data.write(to: url, options: .atomic)
    print("Wrote \(file.path) (\(file.data.count) bytes)")
}
