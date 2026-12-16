#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

// Generates a crisp Apple-native macOS AppIcon.iconset (16..1024px) with zero text
// (works cleanly under any future app name): deep obsidian squircle + luminous cyan/indigo core ring.

let fm = FileManager.default
let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Resources/AppIcon.icns"
let outURL = URL(fileURLWithPath: outPath)
try fm.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)

func renderIcon(size: Int) -> Data {
    let s = CGFloat(size)
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    // macOS Big Sur / Sequoia / Tahoe icon grid inset (~10% margin)
    let inset = s * 0.095
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = rect.width * 0.225
    let bgPath = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // Subtle drop shadow
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.018), blur: s * 0.04, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.42))
    ctx.addPath(bgPath)
    ctx.setFillColor(CGColor(red: 0.05, green: 0.06, blue: 0.09, alpha: 1))
    ctx.fillPath()
    ctx.restoreGState()

    // Clip to squircle for gradient & glow
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()

    // Deep obsidian -> midnight indigo vertical gradient
    let bgColors = [
        CGColor(red: 0.04, green: 0.05, blue: 0.08, alpha: 1.0),
        CGColor(red: 0.08, green: 0.10, blue: 0.16, alpha: 1.0),
        CGColor(red: 0.12, green: 0.14, blue: 0.24, alpha: 1.0)
    ] as CFArray
    let bgGrad = CGGradient(colorsSpace: cs, colors: bgColors, locations: [0.0, 0.55, 1.0])!
    ctx.drawLinearGradient(
        bgGrad,
        start: CGPoint(x: s * 0.5, y: rect.minY),
        end: CGPoint(x: s * 0.5, y: rect.maxY),
        options: []
    )

    // Subtle radial ambient glow behind center ring
    let center = CGPoint(x: s * 0.5, y: s * 0.5)
    let glowColors = [
        CGColor(red: 0.22, green: 0.72, blue: 1.0, alpha: 0.34),
        CGColor(red: 0.48, green: 0.38, blue: 1.0, alpha: 0.14),
        CGColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.0)
    ] as CFArray
    let glowGrad = CGGradient(colorsSpace: cs, colors: glowColors, locations: [0.0, 0.48, 1.0])!
    ctx.drawRadialGradient(glowGrad, startCenter: center, startRadius: 0, endCenter: center, endRadius: rect.width * 0.48, options: [])

    // Outer thin precision orbital ring
    let outerR = rect.width * 0.31
    ctx.setStrokeColor(CGColor(red: 0.45, green: 0.80, blue: 1.0, alpha: 0.25))
    ctx.setLineWidth(max(1.0, s * 0.012))
    ctx.addArc(center: center, radius: outerR, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.strokePath()

    // Main luminous gradient ring (cyan -> electric blue -> violet)
    let ringR = rect.width * 0.245
    let ringWidth = max(1.8, s * 0.056)
    ctx.saveGState()
    ctx.setLineCap(.round)
    ctx.setLineWidth(ringWidth)
    let ringPath = CGMutablePath()
    ringPath.addArc(center: center, radius: ringR, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    let strokedRing = ringPath.copy(strokingWithWidth: ringWidth, lineCap: .round, lineJoin: .round, miterLimit: 2)
    ctx.addPath(strokedRing)
    ctx.clip()

    let ringColors = [
        CGColor(red: 0.22, green: 0.88, blue: 1.0, alpha: 1.0),
        CGColor(red: 0.35, green: 0.56, blue: 1.0, alpha: 1.0),
        CGColor(red: 0.68, green: 0.42, blue: 1.0, alpha: 1.0)
    ] as CFArray
    let ringGrad = CGGradient(colorsSpace: cs, colors: ringColors, locations: [0.0, 0.5, 1.0])!
    ctx.drawLinearGradient(
        ringGrad,
        start: CGPoint(x: center.x - ringR, y: center.y + ringR),
        end: CGPoint(x: center.x + ringR, y: center.y - ringR),
        options: []
    )
    ctx.restoreGState()

    // Inner bright core pulse dot (crisp even at 16x16 in System Settings -> Accessibility)
    let dotR = rect.width * 0.088
    let dotColors = [
        CGColor(red: 0.94, green: 0.99, blue: 1.0, alpha: 1.0),
        CGColor(red: 0.34, green: 0.82, blue: 1.0, alpha: 1.0)
    ] as CFArray
    let dotGrad = CGGradient(colorsSpace: cs, colors: dotColors, locations: [0.0, 1.0])!
    ctx.saveGState()
    ctx.addEllipse(in: CGRect(x: center.x - dotR, y: center.y - dotR, width: dotR * 2, height: dotR * 2))
    ctx.clip()
    ctx.drawRadialGradient(dotGrad, startCenter: CGPoint(x: center.x - dotR * 0.2, y: center.y + dotR * 0.2), startRadius: 0, endCenter: center, endRadius: dotR * 1.15, options: [])
    ctx.restoreGState()

    // Crisp Apple glass top hairline highlight inside squircle
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.16))
    ctx.setLineWidth(max(1.0, s * 0.010))
    ctx.addPath(bgPath)
    ctx.strokePath()

    ctx.restoreGState()

    let cgImg = ctx.makeImage()!
    let data = NSMutableData()
    let dest = CGImageDestinationCreateWithData(data as CFMutableData, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, cgImg, nil)
    CGImageDestinationFinalize(dest)
    return data as Data
}

// Write standard macOS .icns container directly (raw PNG chunks: 16..1024px @1x/@2x)
let chunks: [(String, Int)] = [
    ("icp4", 16),
    ("icp5", 32),
    ("icp6", 64),
    ("ic07", 128),
    ("ic08", 256),
    ("ic09", 512),
    ("ic10", 1024),
    ("ic11", 32),
    ("ic12", 64),
    ("ic13", 256),
    ("ic14", 512)
]

var body = Data()
for (fourCC, px) in chunks {
    let png = renderIcon(size: px)
    body.append(contentsOf: fourCC.utf8)
    var chunkLen = UInt32(png.count + 8).bigEndian
    withUnsafeBytes(of: &chunkLen) { body.append(contentsOf: $0) }
    body.append(png)
}

var icns = Data()
icns.append(contentsOf: "icns".utf8)
var totalLen = UInt32(body.count + 8).bigEndian
withUnsafeBytes(of: &totalLen) { icns.append(contentsOf: $0) }
icns.append(body)

try icns.write(to: outURL, options: .atomic)
print("Generated \(outURL.path) (\(icns.count) bytes)")
