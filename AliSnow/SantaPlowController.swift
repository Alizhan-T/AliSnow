import AppKit
import CoreGraphics
import Metal

enum WeatherVehicleKind: String, CaseIterable, Sendable {
    case santaSnowplow
    case sakuraKeiTruck
    case autumnLeafTruck
    case rainTaxi
    case firefliesCamper

    var cruiseSpeedPointsPerSec: Float {
        switch self {
        case .santaSnowplow: return 175.0
        case .sakuraKeiTruck: return 155.0
        case .autumnLeafTruck: return 160.0
        case .rainTaxi: return 215.0
        case .firefliesCamper: return 128.0
        }
    }
}

struct SantaPlowStepResult: Equatable, Sendable {
    var isActive: Bool
    var bladeX: Float
    var direction: Float
    var startedNewPass: Bool
    var finishedPass: Bool
}

/// Pure deterministic state machine for themed bottom-edge vehicles driving across the screen.
struct SantaPlowState: Equatable, Sendable {
    static let spriteWidthPoints: Float = 152.0
    static let spriteHeightPoints: Float = 76.0
    static let bladeOffsetFraction: Float = 0.44

    var isActive: Bool = false
    var centerX: Float = -200
    /// +1.0 driving left-to-right, -1.0 driving right-to-left
    var direction: Float = 1.0
    var speedPointsPerSec: Float = 175.0
    var cooldownRemaining: Float = 12.0
    var autoTriggerThreshold: Float = 0.38
    var cooldownDuration: Float = 45.0

    mutating func summon(viewportWidth: Float, scale: Float, direction overrideDirection: Float? = nil) {
        guard viewportWidth > 1 else { return }
        if isActive { return }
        let s = max(scale, 1.0)
        let halfW = Self.spriteWidthPoints * 0.5 * s
        let nextDir = overrideDirection ?? -direction
        direction = nextDir >= 0 ? 1.0 : -1.0
        centerX = direction > 0 ? (-halfW - 24.0 * s) : (viewportWidth + halfW + 24.0 * s)
        isActive = true
        cooldownRemaining = 0
    }

    func bladeX(scale: Float) -> Float {
        centerX + direction * (Self.spriteWidthPoints * Self.bladeOffsetFraction * max(scale, 1.0))
    }

    mutating func step(
        deltaTime dt: Float,
        viewportWidth: Float,
        scale: Float,
        autoEnabled: Bool,
        peakDrift: Float,
        supportsAccumulation: Bool
    ) -> SantaPlowStepResult {
        let clampedDT = max(0.0001, min(dt, 0.05))
        let s = max(scale, 1.0)
        var started = false
        var finished = false

        if !isActive {
            if cooldownRemaining > 0 {
                cooldownRemaining = max(0, cooldownRemaining - clampedDT)
            }
            if autoEnabled && supportsAccumulation && cooldownRemaining <= 0 && peakDrift >= autoTriggerThreshold && viewportWidth > 1 {
                summon(viewportWidth: viewportWidth, scale: s)
                started = isActive
            }
        }

        if isActive {
            centerX += direction * speedPointsPerSec * s * clampedDT
            let halfW = Self.spriteWidthPoints * 0.5 * s
            let margin = halfW + 40.0 * s
            if (direction > 0 && centerX > viewportWidth + margin) || (direction < 0 && centerX < -margin) {
                isActive = false
                cooldownRemaining = cooldownDuration
                finished = true
            }
        }

        return SantaPlowStepResult(
            isActive: isActive,
            bladeX: bladeX(scale: s),
            direction: direction,
            startedNewPass: started,
            finishedPass: finished
        )
    }
}

enum SantaPlowSprite {
    static func makeTexture(device: MTLDevice, kind: WeatherVehicleKind = .santaSnowplow) -> MTLTexture? {
        guard let cgImage = renderSpriteImage(kind: kind, width: 512, height: 256) else {
            return nil
        }

        let width = cgImage.width
        let height = cgImage.height
        let bytesPerRow = width * 4
        var rawBytes = [UInt8](repeating: 0, count: bytesPerRow * height)

        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &rawBytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: cs,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        ) else {
            return nil
        }

        // Draw right-side-up in Metal top-left texture coordinates
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead]
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            return nil
        }
        texture.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0,
            withBytes: rawBytes,
            bytesPerRow: bytesPerRow
        )
        return texture
    }

    static func renderSpriteImage(width: Int = 512, height: Int = 256) -> CGImage? {
        renderSpriteImage(kind: .santaSnowplow, width: width, height: height)
    }

    static func renderSpriteImage(kind: WeatherVehicleKind, width: Int = 512, height: Int = 256) -> CGImage? {
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.interpolationQuality = .high

        switch kind {
        case .santaSnowplow:
            drawSantaSnowplow(in: ctx, colorSpace: cs)
        case .sakuraKeiTruck:
            drawSakuraKeiTruck(in: ctx, colorSpace: cs)
        case .autumnLeafTruck:
            drawAutumnLeafTruck(in: ctx, colorSpace: cs)
        case .rainTaxi:
            drawRainTaxi(in: ctx, colorSpace: cs)
        case .firefliesCamper:
            drawFirefliesCamper(in: ctx, colorSpace: cs)
        }

        return ctx.makeImage()
    }

    // MARK: - Shared Drawing Primitives

    private static func fillRounded(_ ctx: CGContext, _ rect: CGRect, radius: CGFloat, color: CGColor) {
        let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        ctx.addPath(path)
        ctx.setFillColor(color)
        ctx.fillPath()
    }

    private static func strokeRounded(_ ctx: CGContext, _ rect: CGRect, radius: CGFloat, color: CGColor, lineWidth: CGFloat) {
        let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        ctx.addPath(path)
        ctx.setStrokeColor(color)
        ctx.setLineWidth(lineWidth)
        ctx.strokePath()
    }

    private static func drawGroundShadow(_ ctx: CGContext, x: CGFloat, width: CGFloat) {
        ctx.saveGState()
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.30))
        ctx.fillEllipse(in: CGRect(x: x, y: 10, width: width, height: 24))
        ctx.restoreGState()
    }

    private static func drawWheel(
        _ ctx: CGContext,
        cx: CGFloat,
        cy: CGFloat = 54,
        outerR: CGFloat = 33,
        rimR: CGFloat = 18,
        hubColor: CGColor,
        whitewall: Bool = false
    ) {
        // Wheel well shadow
        ctx.setFillColor(CGColor(red: 0.08, green: 0.08, blue: 0.10, alpha: 0.92))
        ctx.fillEllipse(in: CGRect(x: cx - outerR - 5, y: cy - outerR + 4, width: (outerR + 5) * 2, height: (outerR + 5) * 2))

        // Rubber tire
        ctx.setFillColor(CGColor(red: 0.13, green: 0.14, blue: 0.17, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: cx - outerR, y: cy - outerR, width: outerR * 2, height: outerR * 2))
        ctx.setStrokeColor(CGColor(red: 0.27, green: 0.29, blue: 0.34, alpha: 1))
        ctx.setLineWidth(2.6)
        ctx.strokeEllipse(in: CGRect(x: cx - outerR + 3, y: cy - outerR + 3, width: (outerR - 3) * 2, height: (outerR - 3) * 2))

        if whitewall {
            let wwR = rimR + 6
            ctx.setFillColor(CGColor(red: 0.96, green: 0.95, blue: 0.90, alpha: 0.96))
            ctx.fillEllipse(in: CGRect(x: cx - wwR, y: cy - wwR, width: wwR * 2, height: wwR * 2))
        }

        // Alloy/chrome rim
        ctx.setFillColor(CGColor(red: 0.84, green: 0.88, blue: 0.92, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: cx - rimR, y: cy - rimR, width: rimR * 2, height: rimR * 2))

        // Center hubcap
        let hubR = rimR * 0.44
        ctx.setFillColor(hubColor)
        ctx.fillEllipse(in: CGRect(x: cx - hubR, y: cy - hubR, width: hubR * 2, height: hubR * 2))
    }

    // MARK: - 1. Snow & Blizzard: Santa's Red Snowplow

    private static func drawSantaSnowplow(in ctx: CGContext, colorSpace cs: CGColorSpace) {
        drawGroundShadow(ctx, x: 42, width: 410)

        // Festive presents stacked in the truck bed
        let g1 = CGRect(x: 68, y: 112, width: 58, height: 54)
        fillRounded(ctx, g1, radius: 6, color: CGColor(red: 0.98, green: 0.78, blue: 0.20, alpha: 1))
        ctx.setFillColor(CGColor(red: 0.86, green: 0.14, blue: 0.18, alpha: 1))
        ctx.fill(CGRect(x: g1.midX - 5, y: g1.minY, width: 10, height: g1.height))
        ctx.fill(CGRect(x: g1.minX, y: g1.midY - 5, width: g1.width, height: 10))
        ctx.fillEllipse(in: CGRect(x: g1.midX - 16, y: g1.maxY - 6, width: 16, height: 11))
        ctx.fillEllipse(in: CGRect(x: g1.midX, y: g1.maxY - 6, width: 16, height: 11))

        let g2 = CGRect(x: 118, y: 112, width: 64, height: 68)
        fillRounded(ctx, g2, radius: 7, color: CGColor(red: 0.14, green: 0.62, blue: 0.34, alpha: 1))
        ctx.setFillColor(CGColor(red: 1.0, green: 0.84, blue: 0.24, alpha: 1))
        ctx.fill(CGRect(x: g2.midX - 5, y: g2.minY, width: 10, height: g2.height))
        ctx.fill(CGRect(x: g2.minX, y: g2.midY - 5, width: g2.width, height: 10))
        ctx.fillEllipse(in: CGRect(x: g2.midX - 18, y: g2.maxY - 6, width: 18, height: 12))
        ctx.fillEllipse(in: CGRect(x: g2.midX, y: g2.maxY - 6, width: 18, height: 12))

        let g3 = CGRect(x: 84, y: 164, width: 42, height: 34)
        fillRounded(ctx, g3, radius: 5, color: CGColor(red: 0.24, green: 0.56, blue: 0.96, alpha: 1))
        ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.92))
        ctx.fill(CGRect(x: g3.midX - 4, y: g3.minY, width: 8, height: g3.height))

        // Candy-apple red pickup body (facing right)
        let cabBody = CGMutablePath()
        cabBody.move(to: CGPoint(x: 56, y: 58))
        cabBody.addLine(to: CGPoint(x: 56, y: 118))
        cabBody.addQuadCurve(to: CGPoint(x: 68, y: 128), control: CGPoint(x: 56, y: 128))
        cabBody.addLine(to: CGPoint(x: 192, y: 128))
        cabBody.addLine(to: CGPoint(x: 198, y: 196))
        cabBody.addQuadCurve(to: CGPoint(x: 218, y: 212), control: CGPoint(x: 200, y: 212))
        cabBody.addLine(to: CGPoint(x: 298, y: 212))
        cabBody.addQuadCurve(to: CGPoint(x: 320, y: 194), control: CGPoint(x: 314, y: 212))
        cabBody.addLine(to: CGPoint(x: 344, y: 132))
        cabBody.addLine(to: CGPoint(x: 406, y: 126))
        cabBody.addQuadCurve(to: CGPoint(x: 422, y: 108), control: CGPoint(x: 422, y: 124))
        cabBody.addLine(to: CGPoint(x: 422, y: 60))
        cabBody.addQuadCurve(to: CGPoint(x: 408, y: 50), control: CGPoint(x: 422, y: 50))
        cabBody.addLine(to: CGPoint(x: 68, y: 50))
        cabBody.addQuadCurve(to: CGPoint(x: 56, y: 58), control: CGPoint(x: 56, y: 50))
        cabBody.closeSubpath()

        ctx.saveGState()
        ctx.addPath(cabBody)
        ctx.clip()
        let redColors = [
            CGColor(red: 0.96, green: 0.22, blue: 0.24, alpha: 1),
            CGColor(red: 0.78, green: 0.09, blue: 0.13, alpha: 1),
            CGColor(red: 0.58, green: 0.06, blue: 0.10, alpha: 1)
        ] as CFArray
        if let grad = CGGradient(colorsSpace: cs, colors: redColors, locations: [0.0, 0.58, 1.0]) {
            ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: 212), end: CGPoint(x: 0, y: 50), options: [])
        }
        ctx.setFillColor(CGColor(red: 1.0, green: 0.86, blue: 0.36, alpha: 0.92))
        ctx.fill(CGRect(x: 56, y: 92, width: 366, height: 8))
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.22))
        ctx.fill(CGRect(x: 205, y: 204, width: 108, height: 6))
        ctx.fill(CGRect(x: 344, y: 121, width: 70, height: 6))
        ctx.restoreGState()

        ctx.addPath(cabBody)
        ctx.setStrokeColor(CGColor(red: 0.38, green: 0.04, blue: 0.06, alpha: 0.85))
        ctx.setLineWidth(3.0)
        ctx.strokePath()

        // Cab window with Santa driving
        let winPath = CGMutablePath()
        winPath.move(to: CGPoint(x: 214, y: 132))
        winPath.addLine(to: CGPoint(x: 216, y: 192))
        winPath.addQuadCurve(to: CGPoint(x: 228, y: 200), control: CGPoint(x: 216, y: 200))
        winPath.addLine(to: CGPoint(x: 296, y: 200))
        winPath.addQuadCurve(to: CGPoint(x: 308, y: 188), control: CGPoint(x: 306, y: 200))
        winPath.addLine(to: CGPoint(x: 328, y: 132))
        winPath.closeSubpath()

        ctx.saveGState()
        ctx.addPath(winPath)
        ctx.clip()
        let cabColors = [
            CGColor(red: 0.20, green: 0.24, blue: 0.34, alpha: 1),
            CGColor(red: 0.12, green: 0.14, blue: 0.22, alpha: 1)
        ] as CFArray
        if let grad = CGGradient(colorsSpace: cs, colors: cabColors, locations: [0, 1]) {
            ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: 200), end: CGPoint(x: 0, y: 130), options: [])
        }

        // Santa shoulders, face, beard, hat, steering wheel
        ctx.setFillColor(CGColor(red: 0.86, green: 0.12, blue: 0.16, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 230, y: 112, width: 64, height: 42))
        ctx.setFillColor(CGColor(red: 0.98, green: 0.98, blue: 1.0, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 242, y: 134, width: 42, height: 14))
        ctx.setFillColor(CGColor(red: 1.0, green: 0.84, blue: 0.72, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 244, y: 146, width: 42, height: 40))
        ctx.setFillColor(CGColor(red: 0.98, green: 0.56, blue: 0.56, alpha: 0.7))
        ctx.fillEllipse(in: CGRect(x: 266, y: 158, width: 11, height: 8))
        ctx.setFillColor(CGColor(red: 0.99, green: 0.99, blue: 1.0, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 244, y: 132, width: 44, height: 28))
        ctx.fillEllipse(in: CGRect(x: 264, y: 144, width: 26, height: 18))
        ctx.fillEllipse(in: CGRect(x: 256, y: 152, width: 24, height: 11))
        ctx.setFillColor(CGColor(red: 0.14, green: 0.12, blue: 0.16, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 271, y: 168, width: 5.5, height: 6.5))
        ctx.setFillColor(CGColor(red: 0.96, green: 0.45, blue: 0.45, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 280, y: 161, width: 9, height: 8))

        let hat = CGMutablePath()
        hat.move(to: CGPoint(x: 242, y: 178))
        hat.addQuadCurve(to: CGPoint(x: 284, y: 178), control: CGPoint(x: 265, y: 204))
        hat.addLine(to: CGPoint(x: 236, y: 184))
        hat.closeSubpath()
        ctx.addPath(hat)
        ctx.setFillColor(CGColor(red: 0.92, green: 0.12, blue: 0.16, alpha: 1))
        ctx.fillPath()
        fillRounded(ctx, CGRect(x: 239, y: 174, width: 49, height: 11), radius: 5.5, color: CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 228, y: 180, width: 13, height: 13))

        ctx.setStrokeColor(CGColor(red: 0.18, green: 0.18, blue: 0.22, alpha: 1))
        ctx.setLineWidth(4.5)
        ctx.move(to: CGPoint(x: 312, y: 130))
        ctx.addLine(to: CGPoint(x: 300, y: 152))
        ctx.strokePath()
        ctx.setLineWidth(5.5)
        ctx.move(to: CGPoint(x: 292, y: 146))
        ctx.addLine(to: CGPoint(x: 307, y: 159))
        ctx.strokePath()

        ctx.setFillColor(CGColor(red: 0.85, green: 0.94, blue: 1.0, alpha: 0.14))
        let glass = CGMutablePath()
        glass.move(to: CGPoint(x: 285, y: 200))
        glass.addLine(to: CGPoint(x: 306, y: 200))
        glass.addLine(to: CGPoint(x: 278, y: 132))
        glass.addLine(to: CGPoint(x: 256, y: 132))
        glass.closeSubpath()
        ctx.addPath(glass)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.addPath(winPath)
        ctx.setStrokeColor(CGColor(red: 0.30, green: 0.04, blue: 0.06, alpha: 0.9))
        ctx.setLineWidth(3.0)
        ctx.strokePath()

        // Roof snowplow beacon
        fillRounded(ctx, CGRect(x: 252, y: 211, width: 22, height: 10), radius: 3, color: CGColor(red: 0.22, green: 0.24, blue: 0.28, alpha: 1))
        fillRounded(ctx, CGRect(x: 255, y: 218, width: 16, height: 14), radius: 6, color: CGColor(red: 1.0, green: 0.72, blue: 0.12, alpha: 1))
        ctx.setFillColor(CGColor(red: 1.0, green: 0.94, blue: 0.65, alpha: 0.85))
        ctx.fillEllipse(in: CGRect(x: 259, y: 222, width: 8, height: 7))

        // Lights & bumper
        fillRounded(ctx, CGRect(x: 410, y: 98, width: 15, height: 18), radius: 6, color: CGColor(red: 1.0, green: 0.96, blue: 0.76, alpha: 1))
        strokeRounded(ctx, CGRect(x: 410, y: 98, width: 15, height: 18), radius: 6, color: CGColor(red: 0.72, green: 0.74, blue: 0.80, alpha: 1), lineWidth: 2)
        fillRounded(ctx, CGRect(x: 52, y: 94, width: 10, height: 18), radius: 4, color: CGColor(red: 1.0, green: 0.25, blue: 0.22, alpha: 1))
        fillRounded(ctx, CGRect(x: 44, y: 54, width: 22, height: 14), radius: 5, color: CGColor(red: 0.82, green: 0.86, blue: 0.90, alpha: 1))

        // Hydraulic snowplow arm & curved golden plow blade
        ctx.setFillColor(CGColor(red: 0.22, green: 0.25, blue: 0.30, alpha: 1))
        ctx.fill(CGRect(x: 414, y: 56, width: 38, height: 14))
        ctx.setStrokeColor(CGColor(red: 0.14, green: 0.16, blue: 0.20, alpha: 1))
        ctx.setLineWidth(6)
        ctx.move(to: CGPoint(x: 418, y: 82))
        ctx.addLine(to: CGPoint(x: 454, y: 66))
        ctx.strokePath()

        let blade = CGMutablePath()
        blade.move(to: CGPoint(x: 446, y: 24))
        blade.addLine(to: CGPoint(x: 472, y: 24))
        blade.addQuadCurve(to: CGPoint(x: 498, y: 112), control: CGPoint(x: 456, y: 68))
        blade.addLine(to: CGPoint(x: 478, y: 116))
        blade.addQuadCurve(to: CGPoint(x: 446, y: 24), control: CGPoint(x: 438, y: 68))
        blade.closeSubpath()

        ctx.saveGState()
        ctx.addPath(blade)
        ctx.clip()
        let plowColors = [
            CGColor(red: 1.0, green: 0.84, blue: 0.20, alpha: 1),
            CGColor(red: 0.96, green: 0.62, blue: 0.08, alpha: 1),
            CGColor(red: 0.76, green: 0.40, blue: 0.04, alpha: 1)
        ] as CFArray
        if let grad = CGGradient(colorsSpace: cs, colors: plowColors, locations: [0, 0.65, 1]) {
            ctx.drawLinearGradient(grad, start: CGPoint(x: 498, y: 116), end: CGPoint(x: 446, y: 24), options: [])
        }
        ctx.setFillColor(CGColor(red: 0.96, green: 0.98, blue: 1.0, alpha: 0.85))
        ctx.fillEllipse(in: CGRect(x: 468, y: 20, width: 22, height: 32))
        ctx.restoreGState()

        ctx.addPath(blade)
        ctx.setStrokeColor(CGColor(red: 0.42, green: 0.22, blue: 0.03, alpha: 0.95))
        ctx.setLineWidth(3.0)
        ctx.strokePath()

        let redHub = CGColor(red: 0.84, green: 0.14, blue: 0.18, alpha: 1)
        drawWheel(ctx, cx: 132, cy: 54, outerR: 34, rimR: 19, hubColor: redHub)
        drawWheel(ctx, cx: 356, cy: 54, outerR: 34, rimR: 19, hubColor: redHub)
    }

    // MARK: - 2. Sakura: Japanese White Kei Truck Carrying Cherry Blossoms

    private static func drawSakuraKeiTruck(in ctx: CGContext, colorSpace cs: CGColorSpace) {
        drawGroundShadow(ctx, x: 48, width: 410)

        // Lush cherry blossom branches & overflowing sakura mound in the wooden truck bed
        ctx.setStrokeColor(CGColor(red: 0.36, green: 0.22, blue: 0.18, alpha: 1))
        ctx.setLineWidth(6.5)
        ctx.setLineCap(.round)
        ctx.move(to: CGPoint(x: 92, y: 120))
        ctx.addQuadCurve(to: CGPoint(x: 162, y: 194), control: CGPoint(x: 112, y: 168))
        ctx.move(to: CGPoint(x: 158, y: 124))
        ctx.addQuadCurve(to: CGPoint(x: 242, y: 198), control: CGPoint(x: 206, y: 154))
        ctx.move(to: CGPoint(x: 205, y: 120))
        ctx.addQuadCurve(to: CGPoint(x: 116, y: 186), control: CGPoint(x: 156, y: 148))
        ctx.strokePath()

        let blossomClusters: [(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)] = [
            (92, 152, 34, 0.99, 0.66, 0.80),
            (132, 174, 42, 1.00, 0.78, 0.88),
            (182, 182, 46, 0.99, 0.70, 0.83),
            (236, 172, 40, 1.00, 0.82, 0.91),
            (274, 152, 32, 0.98, 0.64, 0.78),
            (152, 146, 36, 1.00, 0.88, 0.94),
            (214, 148, 38, 1.00, 0.74, 0.86),
            (116, 194, 26, 1.00, 0.90, 0.95),
            (204, 204, 28, 0.99, 0.76, 0.87)
        ]
        for (bx, by, br, r, g, b) in blossomClusters {
            ctx.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 0.96))
            ctx.fillEllipse(in: CGRect(x: bx - br, y: by - br * 0.78, width: br * 2, height: br * 1.56))
            ctx.setFillColor(CGColor(red: 1.0, green: 0.95, blue: 0.98, alpha: 0.75))
            ctx.fillEllipse(in: CGRect(x: bx - br * 0.55, y: by - br * 0.2, width: br * 0.95, height: br * 0.75))
        }

        // Cute warm paper lantern hanging behind cab rail
        fillRounded(ctx, CGRect(x: 276, y: 170, width: 20, height: 26), radius: 9, color: CGColor(red: 1.0, green: 0.84, blue: 0.88, alpha: 1))
        strokeRounded(ctx, CGRect(x: 276, y: 170, width: 20, height: 26), radius: 9, color: CGColor(red: 0.84, green: 0.34, blue: 0.48, alpha: 0.9), lineWidth: 2)

        // Wooden slat sides of the Kei truck bed
        fillRounded(ctx, CGRect(x: 62, y: 112, width: 238, height: 34), radius: 4, color: CGColor(red: 0.76, green: 0.56, blue: 0.36, alpha: 1))
        ctx.setFillColor(CGColor(red: 0.62, green: 0.43, blue: 0.26, alpha: 1))
        ctx.fill(CGRect(x: 64, y: 127, width: 234, height: 3))
        for postX in [CGFloat(72), CGFloat(146), CGFloat(220), CGFloat(290)] {
            fillRounded(ctx, CGRect(x: postX, y: 112, width: 7, height: 38), radius: 2, color: CGColor(red: 0.54, green: 0.36, blue: 0.20, alpha: 1))
        }

        // Cream-white Japanese cab-over Kei truck body + flatbed frame
        let body = CGMutablePath()
        body.move(to: CGPoint(x: 56, y: 60))
        body.addLine(to: CGPoint(x: 56, y: 110))
        body.addQuadCurve(to: CGPoint(x: 66, y: 116), control: CGPoint(x: 56, y: 116))
        body.addLine(to: CGPoint(x: 300, y: 116))
        body.addLine(to: CGPoint(x: 302, y: 196))
        body.addQuadCurve(to: CGPoint(x: 320, y: 210), control: CGPoint(x: 302, y: 210))
        body.addLine(to: CGPoint(x: 416, y: 210))
        body.addQuadCurve(to: CGPoint(x: 436, y: 192), control: CGPoint(x: 434, y: 210))
        body.addLine(to: CGPoint(x: 452, y: 122))
        body.addLine(to: CGPoint(x: 452, y: 62))
        body.addQuadCurve(to: CGPoint(x: 438, y: 50), control: CGPoint(x: 452, y: 50))
        body.addLine(to: CGPoint(x: 68, y: 50))
        body.addQuadCurve(to: CGPoint(x: 56, y: 60), control: CGPoint(x: 56, y: 50))
        body.closeSubpath()

        ctx.saveGState()
        ctx.addPath(body)
        ctx.clip()
        let creamColors = [
            CGColor(red: 0.99, green: 0.98, blue: 0.96, alpha: 1),
            CGColor(red: 0.92, green: 0.91, blue: 0.89, alpha: 1),
            CGColor(red: 0.82, green: 0.81, blue: 0.80, alpha: 1)
        ] as CFArray
        if let grad = CGGradient(colorsSpace: cs, colors: creamColors, locations: [0.0, 0.65, 1.0]) {
            ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: 210), end: CGPoint(x: 0, y: 50), options: [])
        }
        // Soft sakura-pink signature trim stripe
        ctx.setFillColor(CGColor(red: 0.96, green: 0.56, blue: 0.72, alpha: 0.95))
        ctx.fill(CGRect(x: 56, y: 88, width: 396, height: 10))
        // Subtle door panel seam & silver handle
        ctx.setStrokeColor(CGColor(red: 0.70, green: 0.69, blue: 0.70, alpha: 0.85))
        ctx.setLineWidth(2.0)
        ctx.stroke(CGRect(x: 314, y: 64, width: 106, height: 132))
        ctx.restoreGState()

        ctx.addPath(body)
        ctx.setStrokeColor(CGColor(red: 0.45, green: 0.44, blue: 0.48, alpha: 0.85))
        ctx.setLineWidth(2.8)
        ctx.strokePath()

        // Cute cab window with driver
        let win = CGMutablePath()
        win.move(to: CGPoint(x: 320, y: 126))
        win.addLine(to: CGPoint(x: 320, y: 192))
        win.addQuadCurve(to: CGPoint(x: 332, y: 200), control: CGPoint(x: 320, y: 200))
        win.addLine(to: CGPoint(x: 414, y: 200))
        win.addQuadCurve(to: CGPoint(x: 426, y: 186), control: CGPoint(x: 425, y: 200))
        win.addLine(to: CGPoint(x: 438, y: 126))
        win.closeSubpath()

        ctx.saveGState()
        ctx.addPath(win)
        ctx.clip()
        let glassColors = [
            CGColor(red: 0.24, green: 0.30, blue: 0.42, alpha: 1),
            CGColor(red: 0.14, green: 0.18, blue: 0.28, alpha: 1)
        ] as CFArray
        if let grad = CGGradient(colorsSpace: cs, colors: glassColors, locations: [0, 1]) {
            ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: 200), end: CGPoint(x: 0, y: 126), options: [])
        }
        // Cheerful driver wearing a navy cap
        ctx.setFillColor(CGColor(red: 0.22, green: 0.34, blue: 0.54, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 338, y: 110, width: 52, height: 38))
        ctx.setFillColor(CGColor(red: 1.0, green: 0.86, blue: 0.74, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 348, y: 142, width: 34, height: 34))
        ctx.setFillColor(CGColor(red: 0.18, green: 0.22, blue: 0.32, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 344, y: 162, width: 42, height: 16))
        ctx.fill(CGRect(x: 372, y: 164, width: 22, height: 5))
        // Window shine
        ctx.setFillColor(CGColor(red: 1, green: 0.94, blue: 0.97, alpha: 0.16))
        ctx.fill(CGRect(x: 392, y: 126, width: 18, height: 76))
        ctx.restoreGState()

        ctx.addPath(win)
        ctx.setStrokeColor(CGColor(red: 0.35, green: 0.36, blue: 0.42, alpha: 0.9))
        ctx.setLineWidth(2.8)
        ctx.strokePath()

        // Round cute Kei headlight, taillight, bumpers & gentle petal sweeper bar
        ctx.setFillColor(CGColor(red: 1.0, green: 0.97, blue: 0.82, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 436, y: 86, width: 18, height: 18))
        ctx.setStrokeColor(CGColor(red: 0.72, green: 0.74, blue: 0.78, alpha: 1))
        ctx.setLineWidth(2)
        ctx.strokeEllipse(in: CGRect(x: 436, y: 86, width: 18, height: 18))
        fillRounded(ctx, CGRect(x: 52, y: 88, width: 9, height: 16), radius: 3, color: CGColor(red: 0.98, green: 0.30, blue: 0.34, alpha: 1))
        fillRounded(ctx, CGRect(x: 444, y: 54, width: 16, height: 15), radius: 5, color: CGColor(red: 0.74, green: 0.76, blue: 0.80, alpha: 1))
        fillRounded(ctx, CGRect(x: 46, y: 54, width: 16, height: 13), radius: 4, color: CGColor(red: 0.74, green: 0.76, blue: 0.80, alpha: 1))

        // Compact front petal-sweeper brush under front bumper
        fillRounded(ctx, CGRect(x: 454, y: 26, width: 22, height: 22), radius: 6, color: CGColor(red: 0.96, green: 0.62, blue: 0.76, alpha: 1))
        ctx.setStrokeColor(CGColor(red: 0.78, green: 0.38, blue: 0.56, alpha: 0.9))
        ctx.setLineWidth(2)
        for bx in stride(from: CGFloat(458), through: 472, by: 4) {
            ctx.move(to: CGPoint(x: bx, y: 26))
            ctx.addLine(to: CGPoint(x: bx + 2, y: 46))
        }
        ctx.strokePath()

        let pinkHub = CGColor(red: 0.92, green: 0.48, blue: 0.66, alpha: 1)
        drawWheel(ctx, cx: 136, cy: 52, outerR: 31, rimR: 17, hubColor: pinkHub)
        drawWheel(ctx, cx: 374, cy: 52, outerR: 31, rimR: 17, hubColor: pinkHub)
    }

    // MARK: - 3. Autumn: Orange Municipal Leaf-Sweeper Truck

    private static func drawAutumnLeafTruck(in ctx: CGContext, colorSpace cs: CGColorSpace) {
        drawGroundShadow(ctx, x: 44, width: 422)

        // Pile of autumn golden, amber & crimson leaves brimming out of the rear hopper
        let leaves: [(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)] = [
            (92, 168, 30, 0.88, 0.30, 0.12),
            (132, 184, 38, 0.96, 0.54, 0.14),
            (176, 186, 40, 0.98, 0.72, 0.18),
            (218, 174, 34, 0.84, 0.24, 0.12),
            (154, 162, 34, 0.98, 0.62, 0.16),
            (114, 198, 22, 0.98, 0.78, 0.24),
            (196, 200, 24, 0.92, 0.42, 0.14)
        ]
        for (lx, ly, lr, r, g, b) in leaves {
            ctx.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 0.97))
            ctx.fillEllipse(in: CGRect(x: lx - lr, y: ly - lr * 0.72, width: lr * 2, height: lr * 1.44))
        }

        // Rear steel leaf-hopper body
        fillRounded(ctx, CGRect(x: 60, y: 98, width: 182, height: 76), radius: 10, color: CGColor(red: 0.84, green: 0.40, blue: 0.10, alpha: 1))
        strokeRounded(ctx, CGRect(x: 60, y: 98, width: 182, height: 76), radius: 10, color: CGColor(red: 0.48, green: 0.20, blue: 0.05, alpha: 0.9), lineWidth: 2.8)
        // Hopper vertical ribs
        ctx.setStrokeColor(CGColor(red: 0.64, green: 0.28, blue: 0.06, alpha: 0.8))
        ctx.setLineWidth(3)
        for rx in [CGFloat(104), CGFloat(150), CGFloat(196)] {
            ctx.move(to: CGPoint(x: rx, y: 104))
            ctx.addLine(to: CGPoint(x: rx, y: 168))
        }
        ctx.strokePath()

        // Main orange utility chassis & cab
        let cab = CGMutablePath()
        cab.move(to: CGPoint(x: 56, y: 58))
        cab.addLine(to: CGPoint(x: 56, y: 106))
        cab.addLine(to: CGPoint(x: 244, y: 106))
        cab.addLine(to: CGPoint(x: 248, y: 194))
        cab.addQuadCurve(to: CGPoint(x: 266, y: 210), control: CGPoint(x: 248, y: 210))
        cab.addLine(to: CGPoint(x: 346, y: 210))
        cab.addQuadCurve(to: CGPoint(x: 368, y: 190), control: CGPoint(x: 364, y: 210))
        cab.addLine(to: CGPoint(x: 386, y: 130))
        cab.addLine(to: CGPoint(x: 416, y: 124))
        cab.addQuadCurve(to: CGPoint(x: 430, y: 106), control: CGPoint(x: 430, y: 122))
        cab.addLine(to: CGPoint(x: 430, y: 60))
        cab.addQuadCurve(to: CGPoint(x: 416, y: 50), control: CGPoint(x: 430, y: 50))
        cab.addLine(to: CGPoint(x: 68, y: 50))
        cab.addQuadCurve(to: CGPoint(x: 56, y: 58), control: CGPoint(x: 56, y: 50))
        cab.closeSubpath()

        ctx.saveGState()
        ctx.addPath(cab)
        ctx.clip()
        let orangeColors = [
            CGColor(red: 0.99, green: 0.56, blue: 0.14, alpha: 1),
            CGColor(red: 0.90, green: 0.39, blue: 0.08, alpha: 1),
            CGColor(red: 0.68, green: 0.24, blue: 0.05, alpha: 1)
        ] as CFArray
        if let grad = CGGradient(colorsSpace: cs, colors: orangeColors, locations: [0.0, 0.58, 1.0]) {
            ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: 210), end: CGPoint(x: 0, y: 50), options: [])
        }
        // Safety yellow-and-charcoal stripe along chassis
        ctx.setFillColor(CGColor(red: 0.98, green: 0.82, blue: 0.18, alpha: 0.96))
        ctx.fill(CGRect(x: 56, y: 84, width: 374, height: 11))
        ctx.setFillColor(CGColor(red: 0.16, green: 0.16, blue: 0.18, alpha: 0.92))
        for sx in stride(from: CGFloat(64), through: 412, by: 26) {
            ctx.fill(CGRect(x: sx, y: 84, width: 11, height: 11))
        }
        ctx.restoreGState()

        ctx.addPath(cab)
        ctx.setStrokeColor(CGColor(red: 0.44, green: 0.18, blue: 0.04, alpha: 0.9))
        ctx.setLineWidth(2.8)
        ctx.strokePath()

        // Cab window & friendly operator in a warm beanie
        let win = CGMutablePath()
        win.move(to: CGPoint(x: 262, y: 128))
        win.addLine(to: CGPoint(x: 264, y: 192))
        win.addQuadCurve(to: CGPoint(x: 276, y: 200), control: CGPoint(x: 264, y: 200))
        win.addLine(to: CGPoint(x: 344, y: 200))
        win.addQuadCurve(to: CGPoint(x: 356, y: 186), control: CGPoint(x: 355, y: 200))
        win.addLine(to: CGPoint(x: 372, y: 128))
        win.closeSubpath()

        ctx.saveGState()
        ctx.addPath(win)
        ctx.clip()
        ctx.setFillColor(CGColor(red: 0.18, green: 0.22, blue: 0.30, alpha: 1))
        ctx.fill(CGRect(x: 260, y: 126, width: 116, height: 78))
        // Driver in green vest & burgundy beanie
        ctx.setFillColor(CGColor(red: 0.26, green: 0.52, blue: 0.30, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 280, y: 112, width: 54, height: 38))
        ctx.setFillColor(CGColor(red: 0.98, green: 0.82, blue: 0.70, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 292, y: 142, width: 34, height: 36))
        ctx.setFillColor(CGColor(red: 0.64, green: 0.16, blue: 0.20, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 290, y: 164, width: 38, height: 22))
        ctx.setFillColor(CGColor(red: 1.0, green: 0.95, blue: 0.84, alpha: 0.14))
        ctx.fill(CGRect(x: 332, y: 128, width: 16, height: 74))
        ctx.restoreGState()

        ctx.addPath(win)
        ctx.setStrokeColor(CGColor(red: 0.38, green: 0.16, blue: 0.04, alpha: 0.9))
        ctx.setLineWidth(2.8)
        ctx.strokePath()

        // Amber roof work beacon
        fillRounded(ctx, CGRect(x: 274, y: 210, width: 22, height: 9), radius: 3, color: CGColor(red: 0.22, green: 0.24, blue: 0.28, alpha: 1))
        fillRounded(ctx, CGRect(x: 277, y: 217, width: 16, height: 14), radius: 6, color: CGColor(red: 1.0, green: 0.72, blue: 0.12, alpha: 1))

        // Lights
        fillRounded(ctx, CGRect(x: 416, y: 94, width: 15, height: 18), radius: 6, color: CGColor(red: 1.0, green: 0.95, blue: 0.74, alpha: 1))
        fillRounded(ctx, CGRect(x: 52, y: 90, width: 10, height: 16), radius: 3, color: CGColor(red: 0.96, green: 0.22, blue: 0.18, alpha: 1))

        // Front rotary street-sweeper brush & hydraulic bracket
        ctx.setStrokeColor(CGColor(red: 0.22, green: 0.24, blue: 0.28, alpha: 1))
        ctx.setLineWidth(7)
        ctx.move(to: CGPoint(x: 422, y: 74))
        ctx.addLine(to: CGPoint(x: 462, y: 50))
        ctx.strokePath()

        let brushRect = CGRect(x: 438, y: 24, width: 52, height: 50)
        ctx.setFillColor(CGColor(red: 0.96, green: 0.76, blue: 0.16, alpha: 1))
        ctx.fillEllipse(in: brushRect)
        ctx.setStrokeColor(CGColor(red: 0.68, green: 0.42, blue: 0.06, alpha: 0.92))
        ctx.setLineWidth(3)
        ctx.strokeEllipse(in: brushRect)
        // Bristle spokes
        let bcx = brushRect.midX
        let bcy = brushRect.midY
        for step in 0..<8 {
            let a = CGFloat(step) * (.pi / 4.0)
            ctx.move(to: CGPoint(x: bcx + cos(a) * 8, y: bcy + sin(a) * 8))
            ctx.addLine(to: CGPoint(x: bcx + cos(a) * 23, y: bcy + sin(a) * 23))
        }
        ctx.strokePath()
        ctx.setFillColor(CGColor(red: 0.26, green: 0.28, blue: 0.32, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: bcx - 8, y: bcy - 8, width: 16, height: 16))

        let orangeHub = CGColor(red: 0.88, green: 0.42, blue: 0.10, alpha: 1)
        drawWheel(ctx, cx: 134, cy: 54, outerR: 34, rimR: 18, hubColor: orangeHub)
        drawWheel(ctx, cx: 356, cy: 54, outerR: 34, rimR: 18, hubColor: orangeHub)
    }

    // MARK: - 4. Rain & Storm: Iconic Yellow City Taxi

    private static func drawRainTaxi(in ctx: CGContext, colorSpace cs: CGColorSpace) {
        drawGroundShadow(ctx, x: 42, width: 428)

        // Glowing illuminated "TAXI" roof sign
        fillRounded(ctx, CGRect(x: 230, y: 186, width: 64, height: 24), radius: 6, color: CGColor(red: 1.0, green: 0.92, blue: 0.42, alpha: 1))
        strokeRounded(ctx, CGRect(x: 230, y: 186, width: 64, height: 24), radius: 6, color: CGColor(red: 0.16, green: 0.16, blue: 0.18, alpha: 0.92), lineWidth: 2.5)
        ctx.setFillColor(CGColor(red: 0.14, green: 0.14, blue: 0.16, alpha: 0.9))
        for tx in stride(from: CGFloat(240), through: 280, by: 11) {
            ctx.fill(CGRect(x: tx, y: 194, width: 6, height: 8))
        }

        // Sleek 3-box city taxi sedan silhouette
        let sedan = CGMutablePath()
        sedan.move(to: CGPoint(x: 54, y: 60))
        sedan.addLine(to: CGPoint(x: 54, y: 110))
        sedan.addQuadCurve(to: CGPoint(x: 74, y: 124), control: CGPoint(x: 56, y: 122))
        sedan.addLine(to: CGPoint(x: 136, y: 128))
        sedan.addLine(to: CGPoint(x: 178, y: 182))
        sedan.addQuadCurve(to: CGPoint(x: 204, y: 192), control: CGPoint(x: 186, y: 192))
        sedan.addLine(to: CGPoint(x: 312, y: 192))
        sedan.addQuadCurve(to: CGPoint(x: 338, y: 178), control: CGPoint(x: 330, y: 192))
        sedan.addLine(to: CGPoint(x: 378, y: 126))
        sedan.addLine(to: CGPoint(x: 444, y: 118))
        sedan.addQuadCurve(to: CGPoint(x: 462, y: 98), control: CGPoint(x: 462, y: 116))
        sedan.addLine(to: CGPoint(x: 462, y: 60))
        sedan.addQuadCurve(to: CGPoint(x: 446, y: 50), control: CGPoint(x: 462, y: 50))
        sedan.addLine(to: CGPoint(x: 70, y: 50))
        sedan.addQuadCurve(to: CGPoint(x: 54, y: 60), control: CGPoint(x: 54, y: 50))
        sedan.closeSubpath()

        ctx.saveGState()
        ctx.addPath(sedan)
        ctx.clip()
        let taxiColors = [
            CGColor(red: 1.00, green: 0.84, blue: 0.16, alpha: 1),
            CGColor(red: 0.94, green: 0.68, blue: 0.06, alpha: 1),
            CGColor(red: 0.76, green: 0.48, blue: 0.02, alpha: 1)
        ] as CFArray
        if let grad = CGGradient(colorsSpace: cs, colors: taxiColors, locations: [0.0, 0.58, 1.0]) {
            ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: 192), end: CGPoint(x: 0, y: 50), options: [])
        }
        // Classic black-and-white checkered taxi stripe
        let stripeY: CGFloat = 88
        for idx in 0..<24 {
            let x = 82 + CGFloat(idx) * 14
            ctx.setFillColor(idx.isMultiple(of: 2)
                ? CGColor(red: 0.12, green: 0.12, blue: 0.14, alpha: 0.95)
                : CGColor(red: 0.98, green: 0.98, blue: 0.98, alpha: 0.95))
            ctx.fill(CGRect(x: x, y: stripeY + 7, width: 14, height: 7))
            ctx.setFillColor(idx.isMultiple(of: 2)
                ? CGColor(red: 0.98, green: 0.98, blue: 0.98, alpha: 0.95)
                : CGColor(red: 0.12, green: 0.12, blue: 0.14, alpha: 0.95))
            ctx.fill(CGRect(x: x, y: stripeY, width: 14, height: 7))
        }
        // Glossy rain highlight along roof & hood
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.28))
        ctx.fill(CGRect(x: 196, y: 184, width: 124, height: 5))
        ctx.fill(CGRect(x: 378, y: 114, width: 70, height: 5))
        ctx.restoreGState()

        ctx.addPath(sedan)
        ctx.setStrokeColor(CGColor(red: 0.46, green: 0.30, blue: 0.02, alpha: 0.9))
        ctx.setLineWidth(2.8)
        ctx.strokePath()

        // Tinted cabin windows (front + rear)
        let cabinWin = CGMutablePath()
        cabinWin.move(to: CGPoint(x: 156, y: 130))
        cabinWin.addLine(to: CGPoint(x: 188, y: 176))
        cabinWin.addQuadCurve(to: CGPoint(x: 204, y: 182), control: CGPoint(x: 194, y: 182))
        cabinWin.addLine(to: CGPoint(x: 312, y: 182))
        cabinWin.addQuadCurve(to: CGPoint(x: 328, y: 172), control: CGPoint(x: 324, y: 182))
        cabinWin.addLine(to: CGPoint(x: 360, y: 130))
        cabinWin.closeSubpath()

        ctx.saveGState()
        ctx.addPath(cabinWin)
        ctx.clip()
        let winColors = [
            CGColor(red: 0.24, green: 0.32, blue: 0.44, alpha: 1),
            CGColor(red: 0.12, green: 0.16, blue: 0.24, alpha: 1)
        ] as CFArray
        if let grad = CGGradient(colorsSpace: cs, colors: winColors, locations: [0, 1]) {
            ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: 182), end: CGPoint(x: 0, y: 130), options: [])
        }
        // Driver silhouette
        ctx.setFillColor(CGColor(red: 0.10, green: 0.12, blue: 0.16, alpha: 0.85))
        ctx.fillEllipse(in: CGRect(x: 280, y: 138, width: 28, height: 30))
        ctx.fillEllipse(in: CGRect(x: 270, y: 118, width: 46, height: 30))
        // Center B-pillar
        ctx.setFillColor(CGColor(red: 0.14, green: 0.15, blue: 0.18, alpha: 1))
        ctx.fill(CGRect(x: 254, y: 128, width: 10, height: 56))
        // Rain sheen reflection
        ctx.setFillColor(CGColor(red: 0.80, green: 0.92, blue: 1.0, alpha: 0.18))
        ctx.fill(CGRect(x: 314, y: 130, width: 18, height: 54))
        ctx.restoreGState()

        ctx.addPath(cabinWin)
        ctx.setStrokeColor(CGColor(red: 0.28, green: 0.22, blue: 0.06, alpha: 0.9))
        ctx.setLineWidth(2.6)
        ctx.strokePath()

        // Headlight, taillight & chrome bumpers
        fillRounded(ctx, CGRect(x: 446, y: 84, width: 18, height: 18), radius: 6, color: CGColor(red: 1.0, green: 0.98, blue: 0.84, alpha: 1))
        fillRounded(ctx, CGRect(x: 50, y: 86, width: 12, height: 18), radius: 4, color: CGColor(red: 1.0, green: 0.22, blue: 0.20, alpha: 1))
        fillRounded(ctx, CGRect(x: 446, y: 52, width: 24, height: 13), radius: 5, color: CGColor(red: 0.84, green: 0.88, blue: 0.92, alpha: 1))
        fillRounded(ctx, CGRect(x: 42, y: 52, width: 22, height: 13), radius: 5, color: CGColor(red: 0.84, green: 0.88, blue: 0.92, alpha: 1))

        let darkHub = CGColor(red: 0.18, green: 0.20, blue: 0.24, alpha: 1)
        drawWheel(ctx, cx: 134, cy: 52, outerR: 32, rimR: 18, hubColor: darkHub)
        drawWheel(ctx, cx: 382, cy: 52, outerR: 32, rimR: 18, hubColor: darkHub)
    }

    // MARK: - 5. Fireflies: Cozy Mint & Cream Night Camper Van

    private static func drawFirefliesCamper(in ctx: CGContext, colorSpace cs: CGColorSpace) {
        drawGroundShadow(ctx, x: 56, width: 406)

        // Roof luggage rack + cozy rolled camping gear & lantern
        ctx.setStrokeColor(CGColor(red: 0.78, green: 0.82, blue: 0.86, alpha: 0.95))
        ctx.setLineWidth(4)
        ctx.move(to: CGPoint(x: 118, y: 202))
        ctx.addLine(to: CGPoint(x: 118, y: 218))
        ctx.addLine(to: CGPoint(x: 324, y: 218))
        ctx.addLine(to: CGPoint(x: 324, y: 202))
        ctx.strokePath()
        fillRounded(ctx, CGRect(x: 134, y: 204, width: 82, height: 22), radius: 9, color: CGColor(red: 0.82, green: 0.44, blue: 0.26, alpha: 1))
        fillRounded(ctx, CGRect(x: 224, y: 204, width: 58, height: 18), radius: 7, color: CGColor(red: 0.94, green: 0.78, blue: 0.34, alpha: 1))
        // Tiny warm camping lantern on rack
        fillRounded(ctx, CGRect(x: 292, y: 204, width: 18, height: 24), radius: 5, color: CGColor(red: 1.0, green: 0.88, blue: 0.44, alpha: 1))
        strokeRounded(ctx, CGRect(x: 292, y: 204, width: 18, height: 24), radius: 5, color: CGColor(red: 0.32, green: 0.28, blue: 0.22, alpha: 0.9), lineWidth: 2)

        // Rounded retro camper van silhouette
        let van = CGMutablePath()
        van.move(to: CGPoint(x: 68, y: 66))
        van.addLine(to: CGPoint(x: 68, y: 174))
        van.addQuadCurve(to: CGPoint(x: 102, y: 204), control: CGPoint(x: 68, y: 204))
        van.addLine(to: CGPoint(x: 404, y: 204))
        van.addQuadCurve(to: CGPoint(x: 438, y: 174), control: CGPoint(x: 432, y: 204))
        van.addLine(to: CGPoint(x: 452, y: 112))
        van.addLine(to: CGPoint(x: 452, y: 64))
        van.addQuadCurve(to: CGPoint(x: 436, y: 50), control: CGPoint(x: 452, y: 50))
        van.addLine(to: CGPoint(x: 84, y: 50))
        van.addQuadCurve(to: CGPoint(x: 68, y: 66), control: CGPoint(x: 68, y: 50))
        van.closeSubpath()

        ctx.saveGState()
        ctx.addPath(van)
        ctx.clip()
        // Cream top half
        ctx.setFillColor(CGColor(red: 0.96, green: 0.94, blue: 0.86, alpha: 1))
        ctx.fill(CGRect(x: 64, y: 116, width: 392, height: 92))
        // Sage-mint bottom half gradient
        let mintColors = [
            CGColor(red: 0.32, green: 0.68, blue: 0.56, alpha: 1),
            CGColor(red: 0.20, green: 0.50, blue: 0.42, alpha: 1),
            CGColor(red: 0.14, green: 0.36, blue: 0.30, alpha: 1)
        ] as CFArray
        if let grad = CGGradient(colorsSpace: cs, colors: mintColors, locations: [0.0, 0.55, 1.0]) {
            ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: 118), end: CGPoint(x: 0, y: 50), options: [])
        }
        // Chrome beltline divider
        ctx.setFillColor(CGColor(red: 0.86, green: 0.90, blue: 0.92, alpha: 0.96))
        ctx.fill(CGRect(x: 66, y: 114, width: 388, height: 6))
        ctx.restoreGState()

        ctx.addPath(van)
        ctx.setStrokeColor(CGColor(red: 0.12, green: 0.28, blue: 0.24, alpha: 0.9))
        ctx.setLineWidth(2.8)
        ctx.strokePath()

        // Cozy warm amber glowing camper windows
        let windowRects = [
            CGRect(x: 92, y: 132, width: 68, height: 54),
            CGRect(x: 174, y: 132, width: 72, height: 54),
            CGRect(x: 260, y: 132, width: 68, height: 54),
            CGRect(x: 342, y: 132, width: 84, height: 54)
        ]
        for (idx, wRect) in windowRects.enumerated() {
            ctx.saveGState()
            let path = CGPath(roundedRect: wRect, cornerWidth: 10, cornerHeight: 10, transform: nil)
            ctx.addPath(path)
            ctx.clip()
            let glowColors = (idx == 3
                ? [CGColor(red: 0.36, green: 0.40, blue: 0.46, alpha: 1), CGColor(red: 0.22, green: 0.26, blue: 0.32, alpha: 1)]
                : [CGColor(red: 1.00, green: 0.86, blue: 0.48, alpha: 1), CGColor(red: 0.96, green: 0.62, blue: 0.24, alpha: 1)]) as CFArray
            if let grad = CGGradient(colorsSpace: cs, colors: glowColors, locations: [0, 1]) {
                ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: wRect.maxY), end: CGPoint(x: 0, y: wRect.minY), options: [])
            }
            // Little curtains in the living cabin windows
            if idx < 3 {
                ctx.setFillColor(CGColor(red: 0.88, green: 0.44, blue: 0.32, alpha: 0.85))
                ctx.fill(CGRect(x: wRect.minX, y: wRect.minY + 12, width: 12, height: wRect.height - 12))
                ctx.fill(CGRect(x: wRect.maxX - 12, y: wRect.minY + 12, width: 12, height: wRect.height - 12))
            }
            ctx.restoreGState()
            strokeRounded(ctx, wRect, radius: 10, color: CGColor(red: 0.24, green: 0.28, blue: 0.30, alpha: 0.9), lineWidth: 2.5)
        }

        // Round vintage headlight, taillight & chrome bumpers
        ctx.setFillColor(CGColor(red: 1.0, green: 0.95, blue: 0.72, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 438, y: 78, width: 20, height: 20))
        ctx.setStrokeColor(CGColor(red: 0.80, green: 0.84, blue: 0.86, alpha: 1))
        ctx.setLineWidth(2.4)
        ctx.strokeEllipse(in: CGRect(x: 438, y: 78, width: 20, height: 20))
        ctx.setFillColor(CGColor(red: 0.98, green: 0.28, blue: 0.24, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 62, y: 80, width: 12, height: 18))

        fillRounded(ctx, CGRect(x: 444, y: 52, width: 20, height: 14), radius: 5, color: CGColor(red: 0.86, green: 0.90, blue: 0.92, alpha: 1))
        fillRounded(ctx, CGRect(x: 56, y: 52, width: 20, height: 14), radius: 5, color: CGColor(red: 0.86, green: 0.90, blue: 0.92, alpha: 1))

        let mintHub = CGColor(red: 0.24, green: 0.56, blue: 0.46, alpha: 1)
        drawWheel(ctx, cx: 148, cy: 52, outerR: 32, rimR: 15, hubColor: mintHub, whitewall: true)
        drawWheel(ctx, cx: 376, cy: 52, outerR: 32, rimR: 15, hubColor: mintHub, whitewall: true)
    }
}
