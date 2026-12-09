#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Reproducible pure-vector generator for Unclam's G1-B (Indigo & Warm Coral) macOS AppIcon.
/// Renders lossless PNG iconset sizes following Apple's macOS squircle icon grid (824x824 inside 1024x1024)
/// and compiles them into `Resources/AppIcon.icns` via `/usr/bin/iconutil`.

struct RGBA {
    let r: CGFloat
    let g: CGFloat
    let b: CGFloat
    let a: CGFloat

    init(hex: UInt32, alpha: CGFloat = 1.0) {
        self.r = CGFloat((hex >> 16) & 0xFF) / 255.0
        self.g = CGFloat((hex >> 8) & 0xFF) / 255.0
        self.b = CGFloat(hex & 0xFF) / 255.0
        self.a = alpha
    }

    var cgColor: CGColor {
        CGColor(srgbRed: r, green: g, blue: b, alpha: a)
    }
}

/// Renders the G1-B icon at exact pixel dimension `px x px` and returns lossless PNG data.
func renderIconPNGData(pixelSize px: Int, dpi: Int) throws -> Data {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let ctx = CGContext(
        data: nil,
        width: px,
        height: px,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw NSError(domain: "UnclamIconGen", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create CGContext"])
    }

    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    let s = CGFloat(px) / 1024.0
    // Flip to top-down coordinates (origin top-left, 0..1024)
    ctx.translateBy(x: 0, y: CGFloat(px))
    ctx.scaleBy(x: s, y: -s)

    // 1. Apple HIG macOS icon grid: 824x824 squircle centered inside 1024x1024 canvas
    let tileRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let tileRadius: CGFloat = 185.4
    let tilePath = CGPath(roundedRect: tileRect, cornerWidth: tileRadius, cornerHeight: tileRadius, transform: nil)

    // Soft ambient macOS icon shadow
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -10 * s),
        blur: 24 * s,
        color: RGBA(hex: 0x000000, alpha: 0.22).cgColor
    )
    ctx.setFillColor(RGBA(hex: 0xFFFFFF).cgColor)
    ctx.addPath(tilePath)
    ctx.fillPath()
    ctx.restoreGState()

    // Clip artwork strictly inside the pure white squircle tile
    ctx.saveGState()
    ctx.addPath(tilePath)
    ctx.clip()

    // Pure white crisp tile fill
    ctx.setFillColor(RGBA(hex: 0xFFFFFF).cgColor)
    ctx.fill(tileRect)

    // Map internal artwork coordinates [0..1000] into tileRect (824x824)
    ctx.translateBy(x: tileRect.minX, y: tileRect.minY)
    let u = tileRect.width / 1000.0
    ctx.scaleBy(x: u, y: u)

    // Centering offset (+7 x, +9 y) for exact geometric balance inside 1000x1000
    let ox: CGFloat = 7
    let oy: CGFloat = 9

    // 2. External Display Interlocking Frame (G1-B Indigo & Warm Coral Palette)
    let fLeft: CGFloat = 228 + ox
    let fTop: CGFloat = 200 + oy
    let fRight: CGFloat = 842 + ox
    let fBottom: CGFloat = 710 + oy
    let band: CGFloat = 106
    let outerR: CGFloat = 78

    let xMidL = fLeft + band
    let xMidR = fRight - band
    let yMidT = fTop + band
    let yMidB = fBottom - band
    let cutLeftEnd: CGFloat = 482 + oy
    let cutBottomStart: CGFloat = 500 + ox

    ctx.saveGState()
    let outerFramePath = CGPath(
        roundedRect: CGRect(x: fLeft, y: fTop, width: fRight - fLeft, height: fBottom - fTop),
        cornerWidth: outerR,
        cornerHeight: outerR,
        transform: nil
    )
    ctx.addPath(outerFramePath)
    ctx.clip()

    // Left vertical coral band
    ctx.setFillColor(RGBA(hex: 0xF25C36).cgColor)
    ctx.fill(CGRect(x: fLeft, y: yMidT - 1, width: band, height: cutLeftEnd - (yMidT - 1)))

    // Top horizontal ultramarine band
    ctx.setFillColor(RGBA(hex: 0x2B50EC).cgColor)
    ctx.fill(CGRect(x: xMidL - 1, y: fTop, width: (xMidR + 1) - (xMidL - 1), height: band))

    // Right vertical sky-azure band
    ctx.setFillColor(RGBA(hex: 0x29B6F6).cgColor)
    ctx.fill(CGRect(x: xMidR, y: yMidT - 1, width: band, height: (yMidB + 1) - (yMidT - 1)))

    // Bottom horizontal warm apricot-amber band
    ctx.setFillColor(RGBA(hex: 0xFA9438).cgColor)
    ctx.fill(CGRect(x: cutBottomStart, y: yMidB, width: (xMidR + 1) - cutBottomStart, height: band))

    // Multiply-style overlapping corner blocks
    ctx.setFillColor(RGBA(hex: 0x272264).cgColor)
    ctx.fill(CGRect(x: fLeft, y: fTop, width: band, height: band))

    ctx.setFillColor(RGBA(hex: 0x1D3B94).cgColor)
    ctx.fill(CGRect(x: xMidR, y: fTop, width: band, height: band))

    ctx.setFillColor(RGBA(hex: 0x1C5C59).cgColor)
    ctx.fill(CGRect(x: xMidR, y: yMidB, width: band, height: band))

    ctx.restoreGState()

    // 3. Lower-Left Dormant Laptop (friendly matte slate-gray silhouette)
    let lapX: CGFloat = 178 + ox
    let lapY: CGFloat = 514 + oy
    let lapW: CGFloat = 290
    let lapH: CGFloat = 206
    let lapR: CGFloat = 26

    let lidPath = CGMutablePath()
    lidPath.move(to: CGPoint(x: lapX, y: lapY + lapH))
    lidPath.addLine(to: CGPoint(x: lapX, y: lapY + lapR))
    lidPath.addArc(center: CGPoint(x: lapX + lapR, y: lapY + lapR), radius: lapR, startAngle: .pi, endAngle: 1.5 * .pi, clockwise: false)
    lidPath.addLine(to: CGPoint(x: lapX + lapW - lapR, y: lapY))
    lidPath.addArc(center: CGPoint(x: lapX + lapW - lapR, y: lapY + lapR), radius: lapR, startAngle: 1.5 * .pi, endAngle: 0, clockwise: false)
    lidPath.addLine(to: CGPoint(x: lapX + lapW, y: lapY + lapH))
    lidPath.closeSubpath()

    ctx.setFillColor(RGBA(hex: 0x808995).cgColor)
    ctx.addPath(lidPath)
    ctx.fillPath()

    let bezel: CGFloat = 28
    let screenRect = CGRect(
        x: lapX + bezel,
        y: lapY + bezel,
        width: lapW - bezel * 2,
        height: lapH - bezel - 26
    )
    let screenPath = CGPath(roundedRect: screenRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
    ctx.setFillColor(RGBA(hex: 0xE3E7ED).cgColor)
    ctx.addPath(screenPath)
    ctx.fillPath()

    let baseX: CGFloat = 144 + ox
    let baseY: CGFloat = 742 + oy
    let baseW: CGFloat = 358
    let baseH: CGFloat = 40
    let basePath = CGPath(roundedRect: CGRect(x: baseX, y: baseY, width: baseW, height: baseH), cornerWidth: baseH / 2, cornerHeight: baseH / 2, transform: nil)
    ctx.setFillColor(RGBA(hex: 0x808995).cgColor)
    ctx.addPath(basePath)
    ctx.fillPath()

    ctx.restoreGState()

    // Subtle crisp inner hairline stroke on the white squircle for Light Finder legibility
    ctx.saveGState()
    let borderRect = tileRect.insetBy(dx: 1.5, dy: 1.5)
    let borderPath = CGPath(roundedRect: borderRect, cornerWidth: tileRadius - 1.5, cornerHeight: tileRadius - 1.5, transform: nil)
    ctx.setStrokeColor(RGBA(hex: 0x000000, alpha: 0.07).cgColor)
    ctx.setLineWidth(3.0)
    ctx.addPath(borderPath)
    ctx.strokePath()
    ctx.restoreGState()

    guard let cgImage = ctx.makeImage() else {
        throw NSError(domain: "UnclamIconGen", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to make CGImage"])
    }

    let data = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
        throw NSError(domain: "UnclamIconGen", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to create PNG destination"])
    }
    let props: [CFString: Any] = [
        kCGImagePropertyDPIWidth: dpi,
        kCGImagePropertyDPIHeight: dpi
    ]
    CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
    guard CGImageDestinationFinalize(dest) else {
        throw NSError(domain: "UnclamIconGen", code: 4, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize PNG"])
    }
    return data as Data
}

func appendUInt32BE(_ value: UInt32, to data: inout Data) {
    var be = value.bigEndian
    withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
}

// Entrypoint:
//   Scripts/generate-app-icon.swift [output_icns_path] [optional_verify_png_path]
//   Scripts/generate-app-icon.swift --png <pixel_size> <output_png_path>
let args = Array(CommandLine.arguments.dropFirst())
if args.count == 3, args[0] == "--png", let px = Int(args[1]), px > 0 {
    let outURL = URL(fileURLWithPath: args[2])
    let png = try renderIconPNGData(pixelSize: px, dpi: 144)
    try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try png.write(to: outURL)
    print("Generated lossless vector PNG (\(px)x\(px), \(png.count) bytes) at \(outURL.path)")
    exit(0)
}

let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let outputIcnsURL = args.count >= 1
    ? URL(fileURLWithPath: args[0])
    : cwd.appendingPathComponent("Resources/AppIcon.icns")
let verifyPngURL = args.count >= 2 ? URL(fileURLWithPath: args[1]) : nil

// Standard macOS PNG-backed ICNS chunk OSTypes covering 16pt..512pt @1x and @2x
let specs: [(osType: String, px: Int, dpi: Int)] = [
    ("icp4", 16, 72),
    ("ic11", 32, 144),
    ("icp5", 32, 72),
    ("ic12", 64, 144),
    ("ic07", 128, 72),
    ("ic13", 256, 144),
    ("ic08", 256, 72),
    ("ic14", 512, 144),
    ("ic09", 512, 72),
    ("ic10", 1024, 144)
]

var body = Data()
var png1024: Data?

for spec in specs {
    let png = try renderIconPNGData(pixelSize: spec.px, dpi: spec.dpi)
    if spec.px == 1024 {
        png1024 = png
    }
    body.append(contentsOf: spec.osType.utf8)
    appendUInt32BE(UInt32(8 + png.count), to: &body)
    body.append(png)
}

var icns = Data()
icns.append(contentsOf: "icns".utf8)
appendUInt32BE(UInt32(8 + body.count), to: &icns)
icns.append(body)

try FileManager.default.createDirectory(at: outputIcnsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
try icns.write(to: outputIcnsURL)

if let verifyPngURL, let png1024 {
    try png1024.write(to: verifyPngURL)
}

// Self-verify via macOS AppKit NSImage
guard let loaded = NSImage(contentsOf: outputIcnsURL), loaded.representations.count == specs.count else {
    fputs("Verification failed: AppKit did not decode all \(specs.count) icon representations\n", stderr)
    exit(1)
}

print("Generated & verified lossless vector AppIcon.icns (\(icns.count) bytes, \(loaded.representations.count) representations) at \(outputIcnsURL.path)")
