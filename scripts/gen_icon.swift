#!/usr/bin/env swift
// Prism AppIcon Generator — macOS Industrial Topographic Ceramic Design Language
// Uses the C2 Topographic Isoline Generator (Marching Squares) for ceramic contour lines.
// Pure CoreGraphics + ImageIO, zero dependencies.

import CoreGraphics
import CoreText
import Foundation
import ImageIO

func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
    CGColor(red: r, green: g, blue: b, alpha: a)
}

func drawLinearGradient(
    in ctx: CGContext,
    colors: [CGColor],
    locations: [CGFloat],
    start: CGPoint,
    end: CGPoint
) {
    let space = CGColorSpaceCreateDeviceRGB()
    guard let grad = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: locations) else { return }
    ctx.drawLinearGradient(grad, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

func drawCornerTicks(in ctx: CGContext, rect: CGRect, inset: CGFloat, arm: CGFloat, color: CGColor) {
    ctx.saveGState()
    ctx.setStrokeColor(color)
    ctx.setLineWidth(3.0)
    ctx.setLineCap(.butt)

    let points = [
        CGPoint(x: rect.minX + inset, y: rect.maxY - inset),
        CGPoint(x: rect.maxX - inset, y: rect.maxY - inset),
        CGPoint(x: rect.minX + inset, y: rect.minY + inset),
        CGPoint(x: rect.maxX - inset, y: rect.minY + inset)
    ]

    for p in points {
        ctx.move(to: CGPoint(x: p.x - arm, y: p.y))
        ctx.addLine(to: CGPoint(x: p.x + arm, y: p.y))
        ctx.move(to: CGPoint(x: p.x, y: p.y - arm))
        ctx.addLine(to: CGPoint(x: p.x, y: p.y + arm))
    }
    ctx.strokePath()
    ctx.restoreGState()
}

// MARK: - C2 Topographic Isoline Generator (Marching Squares)

struct TopoField {
    let rect: CGRect
    let cols: Int
    let rows: Int
    let values: [Double]

    init(rect: CGRect, cols: Int = 110, rows: Int = 110) {
        self.rect = rect
        self.cols = cols
        self.rows = rows

        var grid = [Double](repeating: 0.0, count: (rows + 1) * (cols + 1))
        for j in 0...rows {
            let v = Double(j) / Double(rows)
            for i in 0...cols {
                let u = Double(i) / Double(cols)
                grid[j * (cols + 1) + i] = Self.sampleElevation(u: u, v: v)
            }
        }
        self.values = grid
    }

    private static func sampleElevation(u: Double, v: Double) -> Double {
        let wu = u + 0.075 * sin(v * 5.4 + 0.5) + 0.032 * cos(u * 7.2 - v * 3.6)
        let wv = v + 0.072 * cos(u * 4.9 - 0.35) + 0.030 * sin(v * 6.8 + u * 2.9)

        let d1x = (wu - 0.14) / 0.25
        let d1y = (wv - 0.88) / 0.28
        let peak1 = 1.18 * exp(-(d1x * d1x + d1y * d1y))

        let d2x = (wu - 0.96) / 0.24
        let d2y = (wv - 0.54) / 0.34
        let peak2 = 1.02 * exp(-(d2x * d2x + d2y * d2y))

        let d3x = (wu - 0.18) / 0.27
        let d3y = (wv - 0.16) / 0.22
        let peak3 = 0.62 * exp(-(d3x * d3x + d3y * d3y))

        let diag = (wu * 0.72 + wv * 0.68 - 0.82) / 0.22
        let ridge = 0.24 * exp(-(diag * diag))

        let ripple = 0.055 * sin(wu * 8.5 + wv * 4.2) * cos(wv * 6.0 - wu * 3.0)

        return peak1 + peak2 + peak3 + ridge + ripple
    }

    func buildPaths(levels: [Double]) -> (minor: CGPath, major: CGPath) {
        let minorPath = CGMutablePath()
        let majorPath = CGMutablePath()

        let dx = rect.width / CGFloat(cols)
        let dy = rect.height / CGFloat(rows)
        let stride = cols + 1

        @inline(__always)
        func lerp(_ a: CGFloat, _ b: CGFloat, _ va: Double, _ vb: Double, _ level: Double) -> CGFloat {
            let denom = vb - va
            if abs(denom) < 1e-7 { return (a + b) * 0.5 }
            let t = min(max((level - va) / denom, 0.0), 1.0)
            return a + (b - a) * CGFloat(t)
        }

        for (idx, level) in levels.enumerated() {
            let target = (idx % 4 == 0) ? majorPath : minorPath

            for j in 0..<rows {
                let y0 = rect.minY + CGFloat(j) * dy
                let y1 = y0 + dy
                let row0 = j * stride
                let row1 = (j + 1) * stride

                for i in 0..<cols {
                    let vBL = values[row0 + i]
                    let vBR = values[row0 + i + 1]
                    let vTR = values[row1 + i + 1]
                    let vTL = values[row1 + i]

                    var mask = 0
                    if vBL >= level { mask |= 1 }
                    if vBR >= level { mask |= 2 }
                    if vTR >= level { mask |= 4 }
                    if vTL >= level { mask |= 8 }

                    if mask == 0 || mask == 15 { continue }

                    let x0 = rect.minX + CGFloat(i) * dx
                    let x1 = x0 + dx

                    @inline(__always)
                    func edgePoint(_ edge: Int) -> CGPoint {
                        switch edge {
                        case 0: return CGPoint(x: lerp(x0, x1, vBL, vBR, level), y: y0)
                        case 1: return CGPoint(x: x1, y: lerp(y0, y1, vBR, vTR, level))
                        case 2: return CGPoint(x: lerp(x0, x1, vTL, vTR, level), y: y1)
                        default: return CGPoint(x: x0, y: lerp(y0, y1, vBL, vTL, level))
                        }
                    }

                    @inline(__always)
                    func addSeg(_ e1: Int, _ e2: Int) {
                        target.move(to: edgePoint(e1))
                        target.addLine(to: edgePoint(e2))
                    }

                    switch mask {
                    case 1, 14: addSeg(3, 0)
                    case 2, 13: addSeg(0, 1)
                    case 3, 12: addSeg(3, 1)
                    case 4, 11: addSeg(1, 2)
                    case 5:
                        let center = 0.25 * (vBL + vBR + vTR + vTL)
                        if center >= level { addSeg(3, 2); addSeg(0, 1) } else { addSeg(3, 0); addSeg(1, 2) }
                    case 6, 9: addSeg(0, 2)
                    case 7, 8: addSeg(3, 2)
                    case 10:
                        let center = 0.25 * (vBL + vBR + vTR + vTL)
                        if center >= level { addSeg(3, 0); addSeg(1, 2) } else { addSeg(3, 2); addSeg(0, 1) }
                    default: break
                    }
                }
            }
        }

        return (minorPath, majorPath)
    }
}

func makeChamferedSlabPath(rect: CGRect, radius: CGFloat, bottomRightChamfer: CGFloat) -> CGPath {
    let p = CGMutablePath()
    let minX = rect.minX, maxX = rect.maxX
    let minY = rect.minY, maxY = rect.maxY

    p.move(to: CGPoint(x: minX + radius, y: maxY))
    p.addLine(to: CGPoint(x: maxX - radius, y: maxY))
    p.addArc(tangent1End: CGPoint(x: maxX, y: maxY), tangent2End: CGPoint(x: maxX, y: maxY - radius), radius: radius)
    p.addLine(to: CGPoint(x: maxX, y: minY + bottomRightChamfer))
    p.addLine(to: CGPoint(x: maxX - bottomRightChamfer, y: minY))
    p.addLine(to: CGPoint(x: minX + radius, y: minY))
    p.addArc(tangent1End: CGPoint(x: minX, y: minY), tangent2End: CGPoint(x: minX, y: minY + radius), radius: radius)
    p.addLine(to: CGPoint(x: minX, y: maxY - radius))
    p.addArc(tangent1End: CGPoint(x: minX, y: maxY), tangent2End: CGPoint(x: minX + radius, y: maxY), radius: radius)
    p.closeSubpath()
    return p
}

func renderPNGData(pixelSize: Int, topoPaths: (minor: CGPath, major: CGPath)) throws -> Data {
    let space = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: pixelSize,
        height: pixelSize,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw NSError(domain: "GenIcon", code: 1)
    }

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    let scale = CGFloat(pixelSize) / 1024.0
    ctx.scaleBy(x: scale, y: scale)

    let squircleRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let squirclePath = CGPath(roundedRect: squircleRect, cornerWidth: 186, cornerHeight: 186, transform: nil)
    let graphite = rgba(0.13, 0.145, 0.175, 1.0)
    let voltYellow = rgba(0.99, 0.87, 0.02, 1.0)

    // 1. Ambient Shadow
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -16), blur: 30, color: rgba(0, 0, 0, 0.22))
    ctx.addPath(squirclePath)
    ctx.setFillColor(rgba(0.965, 0.970, 0.980, 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // 2. Clipped Interior: Pure-Light Ceramic + Original C2 Contours (exact match)
    ctx.saveGState()
    ctx.addPath(squirclePath)
    ctx.clip()

    drawLinearGradient(
        in: ctx,
        colors: [rgba(0.976, 0.980, 0.986, 1.0), rgba(0.896, 0.908, 0.928, 1.0)],
        locations: [0.0, 1.0],
        start: CGPoint(x: 512, y: 924),
        end: CGPoint(x: 512, y: 100)
    )

    ctx.saveGState()
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    ctx.addPath(topoPaths.minor)
    ctx.setStrokeColor(rgba(0.14, 0.17, 0.22, 0.095))
    ctx.setLineWidth(2.0)
    ctx.strokePath()

    ctx.addPath(topoPaths.major)
    ctx.setStrokeColor(rgba(0.14, 0.17, 0.22, 0.125))
    ctx.setLineWidth(2.4)
    ctx.strokePath()
    ctx.restoreGState()

    drawCornerTicks(in: ctx, rect: squircleRect, inset: 74, arm: 11, color: rgba(0.10, 0.12, 0.16, 0.15))

    // 3. Top Matte Graphite Pill Bar (580 x 64)
    let barRect = CGRect(x: 222, y: 696, width: 580, height: 64)
    let barPath = CGPath(roundedRect: barRect, cornerWidth: 26, cornerHeight: 26, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 16, color: rgba(0, 0, 0, 0.16))
    ctx.addPath(barPath)
    ctx.setFillColor(graphite)
    ctx.fillPath()
    ctx.restoreGState()

    for i in 0..<3 {
        let dotRect = CGRect(x: barRect.minX + 28 + CGFloat(i) * 20, y: barRect.midY - 5, width: 10, height: 10)
        ctx.setFillColor(rgba(1, 1, 1, i == 0 ? 0.45 : 0.24))
        ctx.fillEllipse(in: dotRect)
    }

    let pillRect = CGRect(x: barRect.maxX - 96, y: barRect.midY - 12, width: 68, height: 24)
    ctx.addPath(CGPath(roundedRect: pillRect, cornerWidth: 10, cornerHeight: 10, transform: nil))
    ctx.setFillColor(voltYellow)
    ctx.fillPath()

    // 4. Pure-white Chamfered Floating Slab
    let slabRect = CGRect(x: 222, y: 242, width: 580, height: 420)
    let slabPath = makeChamferedSlabPath(rect: slabRect, radius: 52, bottomRightChamfer: 78)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 28, color: rgba(0.08, 0.11, 0.16, 0.16))
    ctx.addPath(slabPath)
    ctx.setFillColor(rgba(0.996, 0.997, 1.0, 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.addPath(slabPath)
    ctx.setLineWidth(3.0)
    ctx.setStrokeColor(rgba(0.14, 0.17, 0.22, 0.08))
    ctx.strokePath()

    // Inlaid 26px Volt-Yellow diagonal hazard stripe along bottom-right chamfer
    ctx.saveGState()
    ctx.addPath(slabPath)
    ctx.clip()
    let stripe = CGMutablePath()
    let maxX = slabRect.maxX, minY = slabRect.minY
    stripe.move(to: CGPoint(x: maxX - 78 - 26, y: minY))
    stripe.addLine(to: CGPoint(x: maxX - 78 + 4, y: minY))
    stripe.addLine(to: CGPoint(x: maxX, y: minY + 78 - 4))
    stripe.addLine(to: CGPoint(x: maxX, y: minY + 78 + 26))
    stripe.closeSubpath()
    ctx.addPath(stripe)
    ctx.setFillColor(voltYellow)
    ctx.fillPath()
    ctx.restoreGState()

    // 5. Hero Emblem inside slab: Prism Dual-Pane + Faceted Optical Prism
    let leftPane = CGRect(x: 286, y: 318, width: 156, height: 268)
    ctx.addPath(CGPath(roundedRect: leftPane, cornerWidth: 28, cornerHeight: 28, transform: nil))
    ctx.setFillColor(graphite)
    ctx.fillPath()

    let rowHeights: [(CGFloat, CGFloat, Bool)] = [
        (522, 92, true),
        (468, 104, false),
        (414, 78, false),
        (360, 96, false)
    ]
    for (ry, rw, isActive) in rowHeights {
        let r = CGRect(x: 312, y: ry, width: rw, height: 22)
        ctx.addPath(CGPath(roundedRect: r, cornerWidth: 9, cornerHeight: 9, transform: nil))
        ctx.setFillColor(isActive ? voltYellow : rgba(1, 1, 1, 0.34))
        ctx.fillPath()
    }

    let rightCenterX: CGFloat = 602
    let rightCenterY: CGFloat = 452

    let prismOuter = CGMutablePath()
    prismOuter.move(to: CGPoint(x: rightCenterX, y: rightCenterY + 132))
    prismOuter.addLine(to: CGPoint(x: rightCenterX + 124, y: rightCenterY))
    prismOuter.addLine(to: CGPoint(x: rightCenterX, y: rightCenterY - 132))
    prismOuter.addLine(to: CGPoint(x: rightCenterX - 124, y: rightCenterY))
    prismOuter.closeSubpath()

    ctx.saveGState()
    ctx.addPath(prismOuter)
    ctx.setLineWidth(28)
    ctx.setLineJoin(.round)
    ctx.setStrokeColor(graphite)
    ctx.strokePath()
    ctx.restoreGState()

    let prismBeam = CGMutablePath()
    prismBeam.move(to: CGPoint(x: rightCenterX + 2, y: rightCenterY + 76))
    prismBeam.addLine(to: CGPoint(x: rightCenterX + 74, y: rightCenterY))
    prismBeam.addLine(to: CGPoint(x: rightCenterX + 2, y: rightCenterY - 76))
    prismBeam.closeSubpath()
    ctx.addPath(prismBeam)
    ctx.setFillColor(voltYellow)
    ctx.fillPath()

    let prismLeft = CGMutablePath()
    prismLeft.move(to: CGPoint(x: rightCenterX - 12, y: rightCenterY + 56))
    prismLeft.addLine(to: CGPoint(x: rightCenterX - 62, y: rightCenterY))
    prismLeft.addLine(to: CGPoint(x: rightCenterX - 12, y: rightCenterY - 56))
    prismLeft.closeSubpath()
    ctx.addPath(prismLeft)
    ctx.setFillColor(graphite)
    ctx.fillPath()

    // 6. Outer Squircle Specular Rim (exact match)
    ctx.saveGState()
    ctx.addPath(squirclePath)
    ctx.setLineWidth(4.0)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    drawLinearGradient(
        in: ctx,
        colors: [rgba(1, 1, 1, 0.88), rgba(1, 1, 1, 0.16)],
        locations: [0.0, 1.0],
        start: CGPoint(x: 512, y: 924),
        end: CGPoint(x: 512, y: 100)
    )
    ctx.restoreGState()

    ctx.restoreGState()

    guard let cgImg = ctx.makeImage() else {
        throw NSError(domain: "GenIcon", code: 2)
    }
    let mutableData = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(mutableData, "public.png" as CFString, 1, nil) else {
        throw NSError(domain: "GenIcon", code: 3)
    }
    CGImageDestinationAddImage(dest, cgImg, nil)
    guard CGImageDestinationFinalize(dest) else {
        throw NSError(domain: "GenIcon", code: 4)
    }
    return mutableData as Data
}

func renderDocIconPNGData(pixelSize: Int, appIconCG: CGImage) throws -> Data {
    let w = pixelSize
    let h = pixelSize
    let cs = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil, width: w, height: h,
        bitsPerComponent: 8, bytesPerRow: 0,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw NSError(domain: "GenIcon", code: 10)
    }

    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    let scale = CGFloat(pixelSize) / 1024.0
    ctx.saveGState()
    ctx.scaleBy(x: scale, y: scale)

    // macOS folded-corner document sheet geometry (in 1024x1024 canvas, origin bottom-left)
    let pageX: CGFloat = 148
    let pageY: CGFloat = 76
    let pageW: CGFloat = 728
    let pageH: CGFloat = 872
    let foldSize: CGFloat = 196
    let cornerR: CGFloat = 46

    let left = pageX
    let right = pageX + pageW
    let bottom = pageY
    let top = pageY + pageH
    let foldLeft = right - foldSize
    let foldBottom = top - foldSize

    let pagePath = CGMutablePath()
    pagePath.move(to: CGPoint(x: left + cornerR, y: bottom))
    pagePath.addLine(to: CGPoint(x: right - cornerR, y: bottom))
    pagePath.addArc(tangent1End: CGPoint(x: right, y: bottom), tangent2End: CGPoint(x: right, y: bottom + cornerR), radius: cornerR)
    pagePath.addLine(to: CGPoint(x: right, y: foldBottom))
    pagePath.addLine(to: CGPoint(x: foldLeft, y: top))
    pagePath.addLine(to: CGPoint(x: left + cornerR, y: top))
    pagePath.addArc(tangent1End: CGPoint(x: left, y: top), tangent2End: CGPoint(x: left, y: top - cornerR), radius: cornerR)
    pagePath.addLine(to: CGPoint(x: left, y: bottom + cornerR))
    pagePath.addArc(tangent1End: CGPoint(x: left, y: bottom), tangent2End: CGPoint(x: left + cornerR, y: bottom), radius: cornerR)
    pagePath.closeSubpath()

    // Soft macOS drop shadow
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -20), blur: 34, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.28))
    ctx.addPath(pagePath)
    ctx.setFillColor(CGColor(red: 0.985, green: 0.988, blue: 0.992, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // Subtle vertical paper gradient
    ctx.saveGState()
    ctx.addPath(pagePath)
    ctx.clip()
    let paperColors = [
        CGColor(red: 0.995, green: 0.996, blue: 0.999, alpha: 1.0),
        CGColor(red: 0.945, green: 0.952, blue: 0.962, alpha: 1.0)
    ] as CFArray
    if let grad = CGGradient(colorsSpace: cs, colors: paperColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(grad, start: CGPoint(x: 512, y: top), end: CGPoint(x: 512, y: bottom), options: [])
    }

    // Center Prism AppIcon emblem (mirrors macOS Xcode/App document icons)
    let iconSize: CGFloat = 456
    let iconRect = CGRect(x: 512 - iconSize / 2.0, y: bottom + 244, width: iconSize, height: iconSize)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 20, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.16))
    ctx.draw(appIconCG, in: iconRect)
    ctx.restoreGState()

    // Bottom "ADDON" type label (macOS Sequoia document typography)
    if pixelSize >= 64 {
        let font = CTFontCreateWithName("HelveticaNeue-Medium" as CFString, 124, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 0.44, green: 0.46, blue: 0.50, alpha: 1.0),
            NSAttributedString.Key(kCTKernAttributeName as String): 6.0
        ]
        let attrStr = NSAttributedString(string: "ADDON", attributes: attrs)
        let line = CTLineCreateWithAttributedString(attrStr)
        let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
        let textX = 512.0 - bounds.width / 2.0 - bounds.origin.x
        let textY = bottom + 86.0
        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: textX, y: textY)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    // Folded dog-ear corner shadow & flap
    let foldCornerR: CGFloat = 28
    let flapPath = CGMutablePath()
    flapPath.move(to: CGPoint(x: foldLeft, y: top))
    flapPath.addLine(to: CGPoint(x: foldLeft, y: foldBottom + foldCornerR))
    flapPath.addArc(tangent1End: CGPoint(x: foldLeft, y: foldBottom), tangent2End: CGPoint(x: foldLeft + foldCornerR, y: foldBottom), radius: foldCornerR)
    flapPath.addLine(to: CGPoint(x: right, y: foldBottom))
    flapPath.closeSubpath()

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: -6, height: -10), blur: 18, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.22))
    ctx.addPath(flapPath)
    ctx.setFillColor(CGColor(red: 0.94, green: 0.95, blue: 0.965, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(flapPath)
    ctx.clip()
    let flapColors = [
        CGColor(red: 0.87, green: 0.885, blue: 0.905, alpha: 1.0),
        CGColor(red: 0.985, green: 0.988, blue: 0.992, alpha: 1.0)
    ] as CFArray
    if let flapGrad = CGGradient(colorsSpace: cs, colors: flapColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            flapGrad,
            start: CGPoint(x: foldLeft, y: foldBottom),
            end: CGPoint(x: foldLeft + foldSize * 0.55, y: foldBottom + foldSize * 0.55),
            options: []
        )
    }
    ctx.restoreGState()

    ctx.restoreGState() // end page clip

    // Crisp 1px outer border stroke
    ctx.addPath(pagePath)
    ctx.setStrokeColor(CGColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.11))
    ctx.setLineWidth(4.0)
    ctx.strokePath()

    ctx.restoreGState()

    guard let cgImg = ctx.makeImage() else {
        throw NSError(domain: "GenIcon", code: 11)
    }
    let mutableData = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(mutableData, "public.png" as CFString, 1, nil) else {
        throw NSError(domain: "GenIcon", code: 12)
    }
    CGImageDestinationAddImage(dest, cgImg, nil)
    guard CGImageDestinationFinalize(dest) else {
        throw NSError(domain: "GenIcon", code: 13)
    }
    return mutableData as Data
}

func buildICNS(chunks: [(String, Int)], render: (Int) throws -> Data) throws -> (icns: Data, png1024: Data?) {
    var body = Data()
    var cache: [Int: Data] = [:]
    for (ostype, px) in chunks {
        let png: Data
        if let cached = cache[px] {
            png = cached
        } else {
            png = try render(px)
            cache[px] = png
        }
        body.append(contentsOf: ostype.utf8)
        var chunkLen = UInt32(8 + png.count).bigEndian
        withUnsafeBytes(of: &chunkLen) { body.append(contentsOf: $0) }
        body.append(png)
    }
    var icns = Data()
    icns.append(contentsOf: "icns".utf8)
    var totalLen = UInt32(8 + body.count).bigEndian
    withUnsafeBytes(of: &totalLen) { icns.append(contentsOf: $0) }
    icns.append(body)
    return (icns, cache[1024])
}

let args = CommandLine.arguments
let outIcnsPath = args.count > 1 ? args[1] : "dist/AppIcon.icns"
var previewPngPath: String? = nil
var docIcnsPath: String? = nil
var argIdx = 2
while argIdx < args.count {
    if args[argIdx] == "--doc-icon", argIdx + 1 < args.count {
        docIcnsPath = args[argIdx + 1]
        argIdx += 2
    } else {
        previewPngPath = args[argIdx]
        argIdx += 1
    }
}

let squircleRect = CGRect(x: 100, y: 100, width: 824, height: 824)
let topoField = TopoField(rect: squircleRect, cols: 110, rows: 110)
let levels = stride(from: 0.08, through: 1.16, by: 0.072).map { $0 }
let topoPaths = topoField.buildPaths(levels: levels)

// Standard Apple ICNS PNG chunk types (native macOS 10.7–15+ support, zero iconutil dependency)
let chunks: [(String, Int)] = [
    ("icp4", 16),   // 16x16
    ("icp5", 32),   // 32x32
    ("ic11", 32),   // 16x16@2x
    ("ic12", 64),   // 32x32@2x
    ("ic07", 128),  // 128x128
    ("ic13", 256),  // 128x128@2x
    ("ic08", 256),  // 256x256
    ("ic14", 512),  // 256x256@2x
    ("ic09", 512),  // 512x512
    ("ic10", 1024)  // 512x512@2x
]

let appResult = try buildICNS(chunks: chunks) { px in
    try renderPNGData(pixelSize: px, topoPaths: topoPaths)
}
if let previewPngPath, let png1024 = appResult.png1024 {
    try png1024.write(to: URL(fileURLWithPath: previewPngPath), options: .atomic)
}
try appResult.icns.write(to: URL(fileURLWithPath: outIcnsPath), options: .atomic)
print("Generated C2 Topographic Ceramic Prism AppIcon at \(outIcnsPath) (\(appResult.icns.count) bytes)")

if let docIcnsPath, let png1024 = appResult.png1024,
   let src = CGImageSourceCreateWithData(png1024 as CFData, nil),
   let appIconCG = CGImageSourceCreateImageAtIndex(src, 0, nil) {
    let docResult = try buildICNS(chunks: chunks) { px in
        try renderDocIconPNGData(pixelSize: px, appIconCG: appIconCG)
    }
    try docResult.icns.write(to: URL(fileURLWithPath: docIcnsPath), options: .atomic)
    print("Generated macOS folded-corner PrismAddonDoc icon at \(docIcnsPath) (\(docResult.icns.count) bytes)")
}
