#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let fileManager = FileManager.default
let repoRoot = URL(fileURLWithPath: fileManager.currentDirectoryPath, isDirectory: true)
let resourcesDir = repoRoot.appendingPathComponent("Resources", isDirectory: true)
let png1024URL = resourcesDir.appendingPathComponent("AppIcon-1024.png")
let icnsURL = resourcesDir.appendingPathComponent("AppIcon.icns")
let iconsetURL = resourcesDir.appendingPathComponent("AppIcon.iconset", isDirectory: true)

/// Builds a smooth macOS continuous-corner squircle via a superellipse (|x/a|^n + |y/b|^n = 1).
func makeSquirclePath(in rect: CGRect, exponent n: CGFloat = 5.0, samples: Int = 360) -> CGPath {
    let path = CGMutablePath()
    let a = rect.width * 0.5
    let b = rect.height * 0.5
    let cx = rect.midX
    let cy = rect.midY
    let p = 2.0 / n

    for i in 0..<samples {
        let theta = (2.0 * CGFloat.pi * CGFloat(i)) / CGFloat(samples)
        let cosT = cos(theta)
        let sinT = sin(theta)
        let x = cx + (cosT >= 0 ? 1.0 : -1.0) * a * pow(abs(cosT), p)
        let y = cy + (sinT >= 0 ? 1.0 : -1.0) * b * pow(abs(sinT), p)
        if i == 0 {
            path.move(to: CGPoint(x: x, y: y))
        } else {
            path.addLine(to: CGPoint(x: x, y: y))
        }
    }
    path.closeSubpath()
    return path
}

func makePillPath(in rect: CGRect, radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
    CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, components: [r, g, b, a])!
}

func renderIcon(size: Int) -> CGImage {
    let s = CGFloat(size)
    let scale = s / 1024.0
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    guard let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        fatalError("Could not allocate CGContext for size \(size)")
    }

    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.clear(CGRect(x: 0, y: 0, width: s, height: s))

    // Standard macOS icon grid: 824x824 squircle centered on 1024x1024 canvas.
    let iconRect = CGRect(x: 100 * scale, y: 100 * scale, width: 824 * scale, height: 824 * scale)
    let squircle = makeSquirclePath(in: iconRect, exponent: 5.0)

    // 1. Soft grounded drop shadow outside the squircle.
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -18 * scale),
        blur: 38 * scale,
        color: rgba(0, 0, 0, 0.42)
    )
    ctx.addPath(squircle)
    ctx.setFillColor(rgba(0.08, 0.09, 0.12, 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // Clip interior layers to the squircle.
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()

    // 2. Deep obsidian-graphite base gradient.
    let baseColors = [
        rgba(0.175, 0.192, 0.236, 1.0), // Top graphite sheen
        rgba(0.098, 0.108, 0.136, 1.0), // Mid obsidian
        rgba(0.052, 0.058, 0.075, 1.0), // Bottom deep obsidian
    ] as CFArray
    let baseGrad = CGGradient(colorsSpace: colorSpace, colors: baseColors, locations: [0.0, 0.48, 1.0])!
    ctx.drawLinearGradient(
        baseGrad,
        start: CGPoint(x: iconRect.midX, y: iconRect.maxY),
        end: CGPoint(x: iconRect.midX, y: iconRect.minY),
        options: []
    )

    // 3. Subtle cool radial ambient glow behind the upper glass menu bar strip.
    let glowColors = [
        rgba(0.42, 0.58, 0.90, 0.26),
        rgba(0.26, 0.40, 0.70, 0.09),
        rgba(0.10, 0.14, 0.25, 0.0),
    ] as CFArray
    let glowGrad = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 0.45, 1.0])!
    let glowCenter = CGPoint(x: iconRect.midX, y: iconRect.maxY - 210 * scale)
    ctx.drawRadialGradient(
        glowGrad,
        startCenter: glowCenter,
        startRadius: 12 * scale,
        endCenter: glowCenter,
        endRadius: 430 * scale,
        options: []
    )

    // Subtle dark vignette at lower edge for calm depth.
    let vignetteColors = [
        rgba(0.0, 0.0, 0.0, 0.0),
        rgba(0.0, 0.0, 0.0, 0.26),
    ] as CFArray
    let vignetteGrad = CGGradient(colorsSpace: colorSpace, colors: vignetteColors, locations: [0.0, 1.0])!
    ctx.drawRadialGradient(
        vignetteGrad,
        startCenter: CGPoint(x: iconRect.midX, y: iconRect.midY + 90 * scale),
        startRadius: 230 * scale,
        endCenter: CGPoint(x: iconRect.midX, y: iconRect.midY),
        endRadius: 560 * scale,
        options: []
    )

    // 4. Sleek translucent glass menu bar strip across the upper third.
    let stripWidth: CGFloat = 656 * scale
    let stripHeight: CGFloat = 148 * scale
    let stripX = iconRect.midX - stripWidth * 0.5
    let stripY = iconRect.maxY - 260 * scale
    let stripRect = CGRect(x: stripX, y: stripY, width: stripWidth, height: stripHeight)
    let stripPath = makePillPath(in: stripRect, radius: stripHeight * 0.5)

    // Floating drop shadow cast by the glass strip.
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -14 * scale),
        blur: 30 * scale,
        color: rgba(0, 0, 0, 0.52)
    )
    ctx.addPath(stripPath)
    ctx.setFillColor(rgba(0.11, 0.13, 0.18, 0.72))
    ctx.fillPath()
    ctx.restoreGState()

    // Glass strip fill and smooth specular sheen.
    ctx.saveGState()
    ctx.addPath(stripPath)
    ctx.clip()

    let glassColors = [
        rgba(0.36, 0.41, 0.50, 0.62),
        rgba(0.20, 0.23, 0.30, 0.46),
        rgba(0.11, 0.13, 0.18, 0.56),
    ] as CFArray
    let glassGrad = CGGradient(colorsSpace: colorSpace, colors: glassColors, locations: [0.0, 0.52, 1.0])!
    ctx.drawLinearGradient(
        glassGrad,
        start: CGPoint(x: stripRect.midX, y: stripRect.maxY),
        end: CGPoint(x: stripRect.midX, y: stripRect.minY),
        options: []
    )

    // Smooth continuous top-edge glass reflection (no hard horizontal cut).
    let sheenColors = [
        rgba(1.0, 1.0, 1.0, 0.22),
        rgba(1.0, 1.0, 1.0, 0.05),
        rgba(1.0, 1.0, 1.0, 0.0),
    ] as CFArray
    let sheenGrad = CGGradient(colorsSpace: colorSpace, colors: sheenColors, locations: [0.0, 0.36, 1.0])!
    ctx.drawLinearGradient(
        sheenGrad,
        start: CGPoint(x: stripRect.midX, y: stripRect.maxY),
        end: CGPoint(x: stripRect.midX, y: stripRect.minY),
        options: []
    )

    // Soft blue-white ambient aura inside the strip behind the dots.
    let dotAuraColors = [
        rgba(0.68, 0.82, 1.0, 0.26),
        rgba(0.46, 0.65, 0.98, 0.07),
        rgba(0.46, 0.65, 0.98, 0.0),
    ] as CFArray
    let dotAura = CGGradient(colorsSpace: colorSpace, colors: dotAuraColors, locations: [0.0, 0.48, 1.0])!
    ctx.drawRadialGradient(
        dotAura,
        startCenter: CGPoint(x: stripRect.midX, y: stripRect.midY),
        startRadius: 8 * scale,
        endCenter: CGPoint(x: stripRect.midX, y: stripRect.midY),
        endRadius: 245 * scale,
        options: []
    )

    ctx.restoreGState()

    // Fine luminous rim around the glass strip (brightest along the top edge).
    ctx.saveGState()
    ctx.addPath(stripPath)
    ctx.setLineWidth(max(1.0, 2.4 * scale))
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    let stripRimColors = [
        rgba(1.0, 1.0, 1.0, 0.46),
        rgba(0.84, 0.90, 1.0, 0.16),
        rgba(1.0, 1.0, 1.0, 0.07),
    ] as CFArray
    let stripRimGrad = CGGradient(colorsSpace: colorSpace, colors: stripRimColors, locations: [0.0, 0.45, 1.0])!
    ctx.drawLinearGradient(
        stripRimGrad,
        start: CGPoint(x: stripRect.midX, y: stripRect.maxY),
        end: CGPoint(x: stripRect.midX, y: stripRect.minY),
        options: []
    )
    ctx.restoreGState()

    // 5. Three crisp luminous dots centered inside the glass menu bar strip.
    let dotDiameter: CGFloat = 56 * scale
    let dotSpacing: CGFloat = 128 * scale
    let dotCenterY = stripRect.midY

    let dotSpecs: [(dx: CGFloat, alpha: CGFloat, glowAlpha: CGFloat)] = [
        (-dotSpacing, 0.90, 0.34),
        (0, 1.0, 0.52),
        (dotSpacing, 0.90, 0.34),
    ]

    for spec in dotSpecs {
        let cx = stripRect.midX + spec.dx
        let cy = dotCenterY
        let center = CGPoint(x: cx, y: cy)

        // Luminous ice-blue halo.
        let haloColors = [
            rgba(0.76, 0.89, 1.0, spec.glowAlpha),
            rgba(0.54, 0.74, 1.0, spec.glowAlpha * 0.24),
            rgba(0.54, 0.74, 1.0, 0.0),
        ] as CFArray
        let halo = CGGradient(colorsSpace: colorSpace, colors: haloColors, locations: [0.0, 0.46, 1.0])!
        ctx.drawRadialGradient(
            halo,
            startCenter: center,
            startRadius: dotDiameter * 0.20,
            endCenter: center,
            endRadius: dotDiameter * 1.30,
            options: []
        )

        let dotRect = CGRect(
            x: cx - dotDiameter * 0.5,
            y: cy - dotDiameter * 0.5,
            width: dotDiameter,
            height: dotDiameter
        )

        // Soft shadow underneath dot.
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -4 * scale),
            blur: 9 * scale,
            color: rgba(0, 0, 0, 0.36)
        )
        ctx.setFillColor(rgba(1.0, 1.0, 1.0, spec.alpha))
        ctx.fillEllipse(in: dotRect)
        ctx.restoreGState()

        // Crisp spherical pearl fill.
        ctx.saveGState()
        ctx.addEllipse(in: dotRect)
        ctx.clip()
        let pearlColors = [
            rgba(1.0, 1.0, 1.0, spec.alpha),
            rgba(0.92, 0.95, 1.0, spec.alpha * 0.96),
            rgba(0.74, 0.83, 0.97, spec.alpha * 0.90),
        ] as CFArray
        let pearlGrad = CGGradient(colorsSpace: colorSpace, colors: pearlColors, locations: [0.0, 0.56, 1.0])!
        ctx.drawLinearGradient(
            pearlGrad,
            start: CGPoint(x: cx, y: dotRect.maxY),
            end: CGPoint(x: cx, y: dotRect.minY),
            options: []
        )
        ctx.restoreGState()
    }

    // 6. Subtle top-edge specular rim on the outer squircle.
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.setLineWidth(max(1.0, 4.0 * scale))
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    let rimColors = [
        rgba(1.0, 1.0, 1.0, 0.38),
        rgba(0.84, 0.89, 1.0, 0.12),
        rgba(1.0, 1.0, 1.0, 0.03),
        rgba(0.0, 0.0, 0.0, 0.24),
    ] as CFArray
    let rimGrad = CGGradient(colorsSpace: colorSpace, colors: rimColors, locations: [0.0, 0.22, 0.72, 1.0])!
    ctx.drawLinearGradient(
        rimGrad,
        start: CGPoint(x: iconRect.midX, y: iconRect.maxY),
        end: CGPoint(x: iconRect.midX, y: iconRect.minY),
        options: []
    )
    ctx.restoreGState()

    ctx.restoreGState() // End squircle clip.

    guard let image = ctx.makeImage() else {
        fatalError("Failed to create CGImage for size \(size)")
    }
    return image
}

func writePNG(_ image: CGImage, to url: URL) {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        fatalError("Failed to create PNG destination at \(url.path)")
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else {
        fatalError("Failed to write PNG to \(url.path)")
    }
}

try fileManager.createDirectory(at: resourcesDir, withIntermediateDirectories: true)
try? fileManager.removeItem(at: iconsetURL)
try fileManager.createDirectory(at: iconsetURL, withIntermediateDirectories: true)

defer {
    try? fileManager.removeItem(at: iconsetURL)
}

let master = renderIcon(size: 1024)
writePNG(master, to: png1024URL)

let entries: [(name: String, size: Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

for entry in entries {
    let img = entry.size == 1024 ? master : renderIcon(size: entry.size)
    writePNG(img, to: iconsetURL.appendingPathComponent(entry.name))
}

let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
process.arguments = ["-c", "icns", iconsetURL.path, "-o", icnsURL.path]
try process.run()
process.waitUntilExit()

guard process.terminationStatus == 0 else {
    fatalError("iconutil failed with exit status \(process.terminationStatus)")
}

print("Generated \(png1024URL.path) and \(icnsURL.path)")
