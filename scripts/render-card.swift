import AppKit
import CoreGraphics
import Foundation

// Renders a sharp 1600x900 (16:9) dark macOS 27 social card comparing the
// Protection Override menu bar clutter before and after hide-ax-indicator.sh.

let W: CGFloat = 1600
let H: CGFloat = 900

func topRect(_ x: CGFloat, _ yFromTop: CGFloat, _ w: CGFloat, _ h: CGFloat) -> NSRect {
    NSRect(x: x, y: H - yFromTop - h, width: w, height: h)
}

func color(_ hex: UInt32, _ alpha: CGFloat = 1.0) -> NSColor {
    let r = CGFloat((hex >> 16) & 0xFF) / 255.0
    let g = CGFloat((hex >> 8) & 0xFF) / 255.0
    let b = CGFloat(hex & 0xFF) / 255.0
    return NSColor(srgbRed: r, green: g, blue: b, alpha: alpha)
}

func systemFont(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont {
    NSFont.systemFont(ofSize: size, weight: weight)
}

func monoFont(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
    NSFont.monospacedSystemFont(ofSize: size, weight: weight)
}

func drawText(
    _ text: String,
    rect: NSRect,
    font: NSFont,
    color: NSColor,
    alignment: NSTextAlignment = .left,
    tracking: CGFloat = 0
) {
    let para = NSMutableParagraphStyle()
    para.alignment = alignment
    para.lineBreakMode = .byTruncatingTail
    var attrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: color,
        .paragraphStyle: para,
    ]
    if tracking != 0 {
        attrs[.kern] = tracking
    }
    let attr = NSAttributedString(string: text, attributes: attrs)
    let size = attr.size()
    let drawY = rect.minY + (rect.height - size.height) / 2.0
    let drawRect = NSRect(x: rect.minX, y: drawY, width: rect.width, height: size.height + 2)
    attr.draw(in: drawRect)
}

func drawTextAt(_ text: String, x: CGFloat, centerYFromTop: CGFloat, font: NSFont, color: NSColor, tracking: CGFloat = 0) -> CGFloat {
    var attrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: color,
    ]
    if tracking != 0 {
        attrs[.kern] = tracking
    }
    let attr = NSAttributedString(string: text, attributes: attrs)
    let size = attr.size()
    let y = H - centerYFromTop - size.height / 2.0
    attr.draw(at: NSPoint(x: x, y: y))
    return size.width
}

func textWidth(_ text: String, font: NSFont, tracking: CGFloat = 0) -> CGFloat {
    var attrs: [NSAttributedString.Key: Any] = [.font: font]
    if tracking != 0 {
        attrs[.kern] = tracking
    }
    return NSAttributedString(string: text, attributes: attrs).size().width
}

func drawRoundedRect(_ rect: NSRect, radius: CGFloat, fill: NSColor? = nil, stroke: NSColor? = nil, lineWidth: CGFloat = 1) {
    let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
    if let fill = fill {
        fill.setFill()
        path.fill()
    }
    if let stroke = stroke {
        stroke.setStroke()
        path.lineWidth = lineWidth
        path.stroke()
    }
}

func drawRadialGlow(ctx: CGContext, centerX: CGFloat, centerYFromTop: CGFloat, radius: CGFloat, hex: UInt32, alpha: CGFloat) {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let c0 = color(hex, alpha).cgColor
    let c1 = color(hex, 0.0).cgColor
    guard let grad = CGGradient(colorsSpace: cs, colors: [c0, c1] as CFArray, locations: [0, 1]) else { return }
    let center = CGPoint(x: centerX, y: H - centerYFromTop)
    ctx.saveGState()
    ctx.drawRadialGradient(grad, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [.drawsAfterEndLocation])
    ctx.restoreGState()
}

func drawLinearGradientRect(ctx: CGContext, rect: NSRect, radius: CGFloat, startHex: UInt32, startAlpha: CGFloat = 1, endHex: UInt32, endAlpha: CGFloat = 1, horizontal: Bool = false) {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let colors = [color(startHex, startAlpha).cgColor, color(endHex, endAlpha).cgColor] as CFArray
    guard let grad = CGGradient(colorsSpace: cs, colors: colors, locations: [0, 1]) else { return }
    ctx.saveGState()
    let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
    path.addClip()
    let p0 = horizontal ? CGPoint(x: rect.minX, y: rect.midY) : CGPoint(x: rect.midX, y: rect.maxY)
    let p1 = horizontal ? CGPoint(x: rect.maxX, y: rect.midY) : CGPoint(x: rect.midX, y: rect.minY)
    ctx.drawLinearGradient(grad, start: p0, end: p1, options: [])
    ctx.restoreGState()
}

func drawSFSymbol(_ name: String, rect: NSRect, tint: NSColor, pointSize: CGFloat, weight: NSFont.Weight = .medium) -> Bool {
    guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil) else {
        return false
    }
    let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        .applying(NSImage.SymbolConfiguration(hierarchicalColor: tint))
    guard let img = base.withSymbolConfiguration(cfg) else {
        return false
    }
    let imgSize = img.size
    let scale = min(rect.width / max(imgSize.width, 1), rect.height / max(imgSize.height, 1), 1.0)
    let w = imgSize.width * scale
    let h = imgSize.height * scale
    let dst = NSRect(x: rect.midX - w / 2.0, y: rect.midY - h / 2.0, width: w, height: h)
    img.draw(in: dst, from: .zero, operation: .sourceOver, fraction: 1.0)
    return true
}

func drawControlCenterIcon(ctx: CGContext, x: CGFloat, centerYFromTop: CGFloat, tint: NSColor) {
    // Classic two-toggle macOS Control Center glyph drawn crisply in vector.
    let w: CGFloat = 18
    let h: CGFloat = 6.2
    let topBar = topRect(x, centerYFromTop - 7.5, w, h)
    let botBar = topRect(x, centerYFromTop + 1.3, w, h)
    drawRoundedRect(topBar, radius: 3.1, stroke: tint, lineWidth: 1.4)
    drawRoundedRect(NSRect(x: topBar.maxX - 6.0, y: topBar.minY + 0.8, width: 4.6, height: 4.6), radius: 2.3, fill: tint)
    drawRoundedRect(botBar, radius: 3.1, fill: tint.withAlphaComponent(0.92))
    drawRoundedRect(NSRect(x: botBar.minX + 1.2, y: botBar.minY + 0.9, width: 4.4, height: 4.4), radius: 2.2, fill: color(0x161D2C, 0.95))
    _ = ctx
}

func drawWifiIcon(ctx: CGContext, x: CGFloat, centerYFromTop: CGFloat, tint: NSColor) {
    let cx = x + 10
    // Battery/Wi-Fi/CC aligned on exact barCenterY
    let cy = H - centerYFromTop - 7.0
    ctx.saveGState()
    ctx.setStrokeColor(tint.cgColor)
    ctx.setFillColor(tint.cgColor)
    ctx.setLineCap(.round)
    ctx.setLineWidth(1.9)
    for r in [CGFloat(5.0), CGFloat(9.2), CGFloat(13.4)] {
        ctx.beginPath()
        ctx.addArc(center: CGPoint(x: cx, y: cy), radius: r, startAngle: CGFloat.pi * 0.24, endAngle: CGFloat.pi * 0.76, clockwise: false)
        ctx.strokePath()
    }
    ctx.fillEllipse(in: CGRect(x: cx - 1.8, y: cy - 1.5, width: 3.6, height: 3.6))
    ctx.restoreGState()
}

func drawBatteryIcon(ctx: CGContext, x: CGFloat, centerYFromTop: CGFloat, tint: NSColor) {
    let body = topRect(x, centerYFromTop - 6.5, 25, 13)
    drawRoundedRect(body, radius: 3.2, stroke: tint.withAlphaComponent(0.65), lineWidth: 1.3)
    let fill = NSRect(x: body.minX + 2.2, y: body.minY + 2.2, width: 17.0, height: body.height - 4.4)
    drawRoundedRect(fill, radius: 1.8, fill: tint)
    let nub = topRect(x + 26.2, centerYFromTop - 2.6, 2.0, 5.2)
    drawRoundedRect(nub, radius: 1.0, fill: tint.withAlphaComponent(0.55))
    _ = ctx
}

func drawCheckmarkCircle(ctx: CGContext, centerX: CGFloat, centerYFromTop: CGFloat, radius: CGFloat, hex: UInt32) {
    let cy = H - centerYFromTop
    let circleRect = NSRect(x: centerX - radius, y: cy - radius, width: radius * 2, height: radius * 2)
    drawRoundedRect(circleRect, radius: radius, fill: color(hex, 0.16), stroke: color(hex, 0.45), lineWidth: 1.2)
    ctx.saveGState()
    ctx.setStrokeColor(color(hex, 1.0).cgColor)
    ctx.setLineWidth(2.4)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.beginPath()
    ctx.move(to: CGPoint(x: centerX - radius * 0.40, y: cy - radius * 0.04))
    ctx.addLine(to: CGPoint(x: centerX - radius * 0.10, y: cy - radius * 0.34))
    ctx.addLine(to: CGPoint(x: centerX + radius * 0.42, y: cy + radius * 0.30))
    ctx.strokePath()
    ctx.restoreGState()
}

func drawMenuBarCard(ctx: CGContext, yTop: CGFloat, isBefore: Bool) {
    let cardX: CGFloat = 80
    let cardW: CGFloat = 1440
    let cardH: CGFloat = 178
    let cardRect = topRect(cardX, yTop, cardW, cardH)

    // Subtle card glow behind BEFORE/AFTER
    if isBefore {
        drawRadialGlow(ctx: ctx, centerX: cardX + cardW * 0.72, centerYFromTop: yTop + 92, radius: 290, hex: 0x0A84FF, alpha: 0.15)
    } else {
        drawRadialGlow(ctx: ctx, centerX: cardX + cardW * 0.80, centerYFromTop: yTop + 92, radius: 270, hex: 0x32D74B, alpha: 0.10)
    }

    // Outer card shell
    ctx.saveGState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.42)
    shadow.shadowBlurRadius = 24
    shadow.shadowOffset = NSSize(width: 0, height: -8)
    shadow.set()
    drawRoundedRect(cardRect, radius: 18, fill: color(0x101622, 0.92), stroke: color(isBefore ? 0x2F4162 : 0x244038, 0.9), lineWidth: 1.2)
    ctx.restoreGState()

    // Card header row
    let badgeHex: UInt32 = isBefore ? 0xFF453A : 0x32D74B
    let dotRect = topRect(cardX + 26, yTop + 25, 10, 10)
    drawRoundedRect(dotRect, radius: 5, fill: color(badgeHex))

    let labelText = isBefore ? "BEFORE" : "AFTER"
    let labelW = drawTextAt(labelText, x: cardX + 44, centerYFromTop: yTop + 30, font: systemFont(13.5, .bold), color: color(badgeHex), tracking: 1.2)

    let subText = isBefore ? "macOS 27.3 / 27.4 default" : "./hide-ax-indicator.sh"
    let subFont = isBefore ? systemFont(14, .medium) : monoFont(13.5, .medium)
    let subColor = isBefore ? color(0x9AA8BE) : color(0x8BE99C)
    _ = drawTextAt(subText, x: cardX + 44 + labelW + 14, centerYFromTop: yTop + 30, font: subFont, color: subColor)

    let rightTag = isBefore ? "2 indicators crowding menu bar" : "0 override indicators"
    let rightTagColor = isBefore ? color(0xFCA5A5, 0.90) : color(0x86EFAC, 0.90)
    drawText(rightTag, rect: topRect(cardX + cardW - 320, yTop + 18, 294, 24), font: systemFont(13, .semibold), color: rightTagColor, alignment: .right)

    // Screen crop container (wallpaper sliver + translucent menu bar)
    let cropX = cardX + 24
    let cropY = yTop + 56
    let cropW = cardW - 48
    let cropH: CGFloat = 78
    let cropRect = topRect(cropX, cropY, cropW, cropH)

    ctx.saveGState()
    let cropPath = NSBezierPath(roundedRect: cropRect, xRadius: 12, yRadius: 12)
    cropPath.addClip()

    // Rich dark wallpaper beneath menu bar
    drawLinearGradientRect(
        ctx: ctx,
        rect: cropRect,
        radius: 0,
        startHex: isBefore ? 0x162444 : 0x0F1D32,
        startAlpha: 1,
        endHex: isBefore ? 0x0C1324 : 0x0B1522,
        endAlpha: 1,
        horizontal: true
    )
    drawRadialGlow(ctx: ctx, centerX: cropX + cropW * 0.25, centerYFromTop: cropY + 72, radius: 340, hex: isBefore ? 0x3B82F6 : 0x14B8A6, alpha: 0.26)
    drawRadialGlow(ctx: ctx, centerX: cropX + cropW * 0.78, centerYFromTop: cropY + 76, radius: 360, hex: isBefore ? 0x6366F1 : 0x0EA5E9, alpha: 0.22)

    // Dark translucent macOS 27 menu bar (top 54px of crop)
    let barH: CGFloat = 54
    let barRect = topRect(cropX, cropY, cropW, barH)
    drawLinearGradientRect(ctx: ctx, rect: barRect, radius: 0, startHex: 0x1B2230, startAlpha: 0.80, endHex: 0x121824, endAlpha: 0.86)
    // Specular hairline bottom border of menu bar
    color(0xFFFFFF, 0.14).setFill()
    NSRect(x: barRect.minX, y: barRect.minY, width: barRect.width, height: 1.0).fill()

    let barCenterY = cropY + barH / 2.0

    // Left menu items (generic macOS look with crisp command symbol instead of trademarked logo)
    let glyphRect = topRect(cropX + 22, barCenterY - 9, 18, 18)
    if !drawSFSymbol("command", rect: glyphRect, tint: color(0xF1F5F9, 0.92), pointSize: 15, weight: .semibold) {
        drawRoundedRect(topRect(cropX + 24, barCenterY - 7, 14, 14), radius: 3, stroke: color(0xF1F5F9), lineWidth: 1.5)
    }
    var mx = cropX + 58
    let leftMenus = ["Finder", "File", "Edit", "View", "Window", "Help"]
    for (idx, item) in leftMenus.enumerated() {
        let f = idx == 0 ? systemFont(15.5, .bold) : systemFont(15.5, .medium)
        let w = drawTextAt(item, x: mx, centerYFromTop: barCenterY, font: f, color: color(0xF8FAFC, idx == 0 ? 0.96 : 0.82))
        mx += w + 26
    }

    // Right status icons anchored identically in BEFORE and AFTER
    let clockText = "Mon 9:41 AM"
    let clockFont = systemFont(15.5, .medium)
    let clockW = textWidth(clockText, font: clockFont)
    let clockX = cropX + cropW - 22 - clockW
    _ = drawTextAt(clockText, x: clockX, centerYFromTop: barCenterY, font: clockFont, color: color(0xF8FAFC, 0.95))

    let ccX = clockX - 38
    drawControlCenterIcon(ctx: ctx, x: ccX, centerYFromTop: barCenterY, tint: color(0xF8FAFC, 0.92))

    let wifiX = ccX - 38
    drawWifiIcon(ctx: ctx, x: wifiX, centerYFromTop: barCenterY, tint: color(0xF8FAFC, 0.92))

    let batteryX = wifiX - 46
    drawBatteryIcon(ctx: ctx, x: batteryX, centerYFromTop: barCenterY, tint: color(0xF8FAFC, 0.92))

    if isBefore {
        // Fallback white AXVisualSupportAgent icon
        let axSize: CGFloat = 28
        let axX = batteryX - 24 - axSize
        let axRect = topRect(axX, barCenterY - axSize / 2.0, axSize, axSize)
        // Coral callout halo around fallback icon
        drawRoundedRect(topRect(axX - 5, barCenterY - axSize / 2.0 - 5, axSize + 10, axSize + 10), radius: 10, fill: color(0xFF453A, 0.14), stroke: color(0xFF453A, 0.72), lineWidth: 1.4)
        drawRoundedRect(axRect, radius: 7, fill: color(0xF8FAFC, 0.97), stroke: color(0xCBD5E1, 0.9), lineWidth: 0.8)
        let axIconRect = topRect(axX + 4, barCenterY - 10, 20, 20)
        if !drawSFSymbol("figure.stand", rect: axIconRect, tint: color(0x0F172A), pointSize: 14, weight: .bold) {
            drawRoundedRect(topRect(axX + 10, barCenterY - 8, 8, 16), radius: 3, fill: color(0x0F172A))
        }

        // Bright blue "System & App Protection Override" Live Activity pill
        let pillText = "System & App Protection Override"
        let pillFont = systemFont(14.5, .semibold)
        let pillTextW = textWidth(pillText, font: pillFont)
        let pillW = pillTextW + 56
        let pillH: CGFloat = 34
        let pillX = axX - 20 - pillW
        let pillRect = topRect(pillX, barCenterY - pillH / 2.0, pillW, pillH)

        // Subtle vibrant blue glow
        ctx.saveGState()
        let glow = NSShadow()
        glow.shadowColor = color(0x0A84FF, 0.70)
        glow.shadowBlurRadius = 16
        glow.shadowOffset = .zero
        glow.set()
        drawRoundedRect(pillRect, radius: pillH / 2.0, fill: color(0x0A84FF))
        ctx.restoreGState()

        drawLinearGradientRect(ctx: ctx, rect: pillRect, radius: pillH / 2.0, startHex: 0x2697FF, endHex: 0x0066E5, horizontal: true)
        drawRoundedRect(pillRect, radius: pillH / 2.0, stroke: color(0xBAE6FD, 0.50), lineWidth: 1.0)

        let shieldRect = topRect(pillX + 13, barCenterY - 9, 18, 18)
        if !drawSFSymbol("hand.raised.shield.fill", rect: shieldRect, tint: .white, pointSize: 13.5, weight: .semibold) {
            _ = drawSFSymbol("shield.fill", rect: shieldRect, tint: .white, pointSize: 13.5, weight: .semibold)
        }
        _ = drawTextAt(pillText, x: pillX + 37, centerYFromTop: barCenterY, font: pillFont, color: .white)

        // Subtle wallpaper annotation ticks inside bottom bleed area
        let pillCenterX = pillX + pillW / 2.0
        let axCenterX = axX + axSize / 2.0
        color(0x60A5FA, 0.85).setFill()
        NSRect(x: pillCenterX - 1, y: H - (cropY + barH + 14), width: 2, height: 11).fill()
        color(0xF87171, 0.85).setFill()
        NSRect(x: axCenterX - 1, y: H - (cropY + barH + 14), width: 2, height: 11).fill()
    } else {
        // Calm dashed spacer highlight hint where the pill used to live
        let calmText = "Open menu bar space restored"
        let calmFont = monoFont(12, .medium)
        let calmW = textWidth(calmText, font: calmFont)
        _ = drawTextAt(calmText, x: batteryX - 28 - calmW, centerYFromTop: barCenterY, font: calmFont, color: color(0x86EFAC, 0.42))
    }

    ctx.restoreGState()
    drawRoundedRect(cropRect, radius: 12, stroke: color(0xFFFFFF, 0.14), lineWidth: 1.0)

    // Bottom annotation row inside card
    let noteY = yTop + 142
    if isBefore {
        let leftNote = "Blue Live Activity pill (DisplayInUseState)"
        let rightNote = "Fallback white AXVisualSupportAgent icon"
        let rightW = textWidth(rightNote, font: monoFont(12, .medium)) + 15
        let rightStart = cropX + cropW - 12 - rightW
        drawRoundedRect(topRect(rightStart, noteY + 7, 8, 8), radius: 4, fill: color(0xF87171))
        _ = drawTextAt(rightNote, x: rightStart + 15, centerYFromTop: noteY + 11, font: monoFont(12, .medium), color: color(0xFCA5A5, 0.95))

        let leftW = textWidth(leftNote, font: monoFont(12, .medium)) + 15
        let leftStart = rightStart - 40 - leftW
        drawRoundedRect(topRect(leftStart, noteY + 7, 8, 8), radius: 4, fill: color(0x60A5FA))
        _ = drawTextAt(leftNote, x: leftStart + 15, centerYFromTop: noteY + 11, font: monoFont(12, .medium), color: color(0x93C5FD, 0.95))
    } else {
        drawRoundedRect(topRect(cropX + 4, noteY + 7, 8, 8), radius: 4, fill: color(0x32D74B))
        _ = drawTextAt("Menu bar clean immediately without rebooting. Wi-Fi, Control Center, and clock stay visible.", x: cropX + 19, centerYFromTop: noteY + 11, font: systemFont(13, .medium), color: color(0xA7F3D0, 0.88))
    }
}

func drawTerminalCard(ctx: CGContext) {
    let x: CGFloat = 80
    let y: CGFloat = 604
    let w: CGFloat = 1440
    let h: CGFloat = 244
    let rect = topRect(x, y, w, h)

    // Shadow
    ctx.saveGState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.50)
    shadow.shadowBlurRadius = 28
    shadow.shadowOffset = NSSize(width: 0, height: -10)
    shadow.set()
    drawRoundedRect(rect, radius: 18, fill: color(0x0B1019, 0.96), stroke: color(0x283549, 0.95), lineWidth: 1.2)
    ctx.restoreGState()

    // Title bar
    let barH: CGFloat = 44
    color(0xFFFFFF, 0.03).setFill()
    let tbRect = topRect(x + 1, y + 1, w - 2, barH)
    NSBezierPath(roundedRect: tbRect, xRadius: 17, yRadius: 17).fill()
    // Square off bottom of titlebar
    color(0x0B1019, 0.96).setFill()
    topRect(x + 1, y + barH - 12, w - 2, 12).fill()
    color(0xFFFFFF, 0.03).setFill()
    topRect(x + 1, y + barH - 12, w - 2, 12).fill()
    color(0xFFFFFF, 0.08).setFill()
    topRect(x, y + barH, w, 1).fill()

    // Traffic lights
    let lights: [UInt32] = [0xFF5F57, 0xFEBC2E, 0x28C840]
    for (i, hex) in lights.enumerated() {
        drawRoundedRect(topRect(x + 22 + CGFloat(i) * 20, y + 16, 12, 12), radius: 6, fill: color(hex, 0.95))
    }
    drawText("zsh  |  ~/Code/barX", rect: topRect(x + 200, y + 10, w - 400, 24), font: monoFont(13, .medium), color: color(0x7B8AA3), alignment: .center)

    // Left column: command + green checks
    let leftX = x + 38
    let promptY = y + 78
    let pW = drawTextAt("$ ", x: leftX, centerYFromTop: promptY, font: monoFont(20, .bold), color: color(0x38BDF8))
    _ = drawTextAt("./hide-ax-indicator.sh", x: leftX + pW, centerYFromTop: promptY, font: monoFont(20, .semibold), color: color(0xF8FAFC))

    let checks = [
        "Live Activity pill hidden",
        "AXVisualSupportAgent icon removed",
        "No sudo, no SIP changes, reversible with restore",
    ]
    for (i, line) in checks.enumerated() {
        let rowY = y + 124 + CGFloat(i) * 38
        drawCheckmarkCircle(ctx: ctx, centerX: leftX + 12, centerYFromTop: rowY, radius: 11, hex: 0x32D74B)
        _ = drawTextAt(line, x: leftX + 36, centerYFromTop: rowY, font: systemFont(18.5, .medium), color: color(0xE2E8F0))
    }

    // Subtle vertical divider
    let divX = x + 818
    color(0xFFFFFF, 0.08).setFill()
    topRect(divX, y + 66, 1, h - 88).fill()

    // Right column: commands & rootless facts
    let rx = divX + 38
    drawText("COMMANDS & DETAILS", rect: topRect(rx, y + 68, 520, 20), font: monoFont(12, .bold), color: color(0x64748B), tracking: 1.4)

    let specs: [(String, String)] = [
        ("status", "./hide-ax-indicator.sh status --json"),
        ("dry-run", "./hide-ax-indicator.sh --dry-run"),
        ("undo", "./hide-ax-indicator.sh restore"),
        ("deps", "bash + built-in /usr/bin/python3"),
    ]
    for (i, (k, v)) in specs.enumerated() {
        let rowY = y + 114 + CGFloat(i) * 32
        let pillRect = topRect(rx, rowY - 12, 82, 24)
        drawRoundedRect(pillRect, radius: 6, fill: color(0x1E293B, 0.9), stroke: color(0x334155, 0.9), lineWidth: 1)
        drawText(k, rect: pillRect, font: monoFont(12.5, .semibold), color: color(0x93C5FD), alignment: .center)
        _ = drawTextAt(v, x: rx + 98, centerYFromTop: rowY, font: monoFont(15, .regular), color: color(0xCBD5E1))
    }
}

func render() throws {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: Int(W),
        pixelsHigh: Int(H),
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        throw NSError(domain: "render-card", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate bitmap"])
    }

    guard let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else {
        throw NSError(domain: "render-card", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to create graphics context"])
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = nsCtx
    let ctx = nsCtx.cgContext

    // Background gradient
    drawLinearGradientRect(ctx: ctx, rect: NSRect(x: 0, y: 0, width: W, height: H), radius: 0, startHex: 0x0A0E17, endHex: 0x06090F)
    drawRadialGlow(ctx: ctx, centerX: 280, centerYFromTop: 120, radius: 520, hex: 0x1D4ED8, alpha: 0.14)
    drawRadialGlow(ctx: ctx, centerX: 1320, centerYFromTop: 480, radius: 560, hex: 0x0EA5E9, alpha: 0.08)
    drawRadialGlow(ctx: ctx, centerX: 1280, centerYFromTop: 790, radius: 420, hex: 0x10B981, alpha: 0.07)

    // Subtle dot grid accent in background
    color(0x94A3B8, 0.055).setFill()
    for gx in stride(from: CGFloat(40), to: W, by: 48) {
        for gy in stride(from: CGFloat(40), to: H, by: 48) {
            NSRect(x: gx, y: gy, width: 1.5, height: 1.5).fill()
        }
    }

    // Header kicker badges
    let badgeRect = topRect(80, 44, 166, 28)
    drawRoundedRect(badgeRect, radius: 14, fill: color(0x0A84FF, 0.15), stroke: color(0x3B82F6, 0.45), lineWidth: 1)
    drawText("macOS 27.3 / 27.4", rect: badgeRect, font: monoFont(12.5, .semibold), color: color(0x93C5FD), alignment: .center)

    let rightBadgeRect = topRect(1284, 44, 236, 28)
    drawRoundedRect(rightBadgeRect, radius: 14, fill: color(0x1E293B, 0.7), stroke: color(0x334155, 0.9), lineWidth: 1)
    drawText("hide-ax-indicator.sh", rect: rightBadgeRect, font: monoFont(12.5, .medium), color: color(0xCBD5E1), alignment: .center)

    // Headline + subtitle
    _ = drawTextAt("Hide the Protection Override pill.", x: 80, centerYFromTop: 112, font: systemFont(44, .bold), color: color(0xF8FAFC), tracking: -0.8)
    _ = drawTextAt("The Dec 1 beta workarounds broke in macOS 27.3 release. One rootless script clears both indicators.", x: 80, centerYFromTop: 158, font: systemFont(19.5, .regular), color: color(0x94A3B8))

    // Hero comparison strips
    drawMenuBarCard(ctx: ctx, yTop: 200, isBefore: true)
    drawMenuBarCard(ctx: ctx, yTop: 400, isBefore: false)

    // Sleek terminal summary card
    drawTerminalCard(ctx: ctx)

    NSGraphicsContext.restoreGraphicsState()

    guard let png = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "render-card", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG"])
    }

    let scriptURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
    let repoRoot = scriptURL.deletingLastPathComponent().deletingLastPathComponent()
    let outURL = repoRoot.appendingPathComponent("assets/hide-ax-indicator-card.png")
    try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try png.write(to: outURL)
    print("Wrote \(outURL.path) (\(rep.pixelsWide)x\(rep.pixelsHigh), \(png.count) bytes)")
}

do {
    try render()
} catch {
    fputs("error: \(error)\n", stderr)
    exit(1)
}
