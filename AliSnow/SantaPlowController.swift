import AppKit
import CoreGraphics
import Metal

struct SantaPlowStepResult: Equatable, Sendable {
    var isActive: Bool
    var bladeX: Float
    var direction: Float
    var startedNewPass: Bool
    var finishedPass: Bool
}

/// Pure deterministic state machine for Santa's snowplow car driving along the bottom of the screen.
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

    mutating func reset() {
        isActive = false
        centerX = -200
        cooldownRemaining = 12.0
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
    static func makeTexture(device: MTLDevice) -> MTLTexture? {
        guard let cgImage = renderSpriteImage(width: 512, height: 256) else {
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

        func fillRounded(_ rect: CGRect, radius: CGFloat, color: CGColor) {
            let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
            ctx.addPath(path)
            ctx.setFillColor(color)
            ctx.fillPath()
        }

        func strokeRounded(_ rect: CGRect, radius: CGFloat, color: CGColor, lineWidth: CGFloat) {
            let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
            ctx.addPath(path)
            ctx.setStrokeColor(color)
            ctx.setLineWidth(lineWidth)
            ctx.strokePath()
        }

        // 1. Soft ground shadow under truck
        ctx.saveGState()
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.30))
        ctx.fillEllipse(in: CGRect(x: 42, y: 10, width: 410, height: 26))
        ctx.restoreGState()

        // 2. Festive presents stacked in the truck bed
        let g1 = CGRect(x: 68, y: 112, width: 58, height: 54)
        fillRounded(g1, radius: 6, color: CGColor(red: 0.98, green: 0.78, blue: 0.20, alpha: 1))
        ctx.setFillColor(CGColor(red: 0.86, green: 0.14, blue: 0.18, alpha: 1))
        ctx.fill(CGRect(x: g1.midX - 5, y: g1.minY, width: 10, height: g1.height))
        ctx.fill(CGRect(x: g1.minX, y: g1.midY - 5, width: g1.width, height: 10))
        ctx.fillEllipse(in: CGRect(x: g1.midX - 16, y: g1.maxY - 6, width: 16, height: 11))
        ctx.fillEllipse(in: CGRect(x: g1.midX, y: g1.maxY - 6, width: 16, height: 11))

        let g2 = CGRect(x: 118, y: 112, width: 64, height: 68)
        fillRounded(g2, radius: 7, color: CGColor(red: 0.14, green: 0.62, blue: 0.34, alpha: 1))
        ctx.setFillColor(CGColor(red: 1.0, green: 0.84, blue: 0.24, alpha: 1))
        ctx.fill(CGRect(x: g2.midX - 5, y: g2.minY, width: 10, height: g2.height))
        ctx.fill(CGRect(x: g2.minX, y: g2.midY - 5, width: g2.width, height: 10))
        ctx.fillEllipse(in: CGRect(x: g2.midX - 18, y: g2.maxY - 6, width: 18, height: 12))
        ctx.fillEllipse(in: CGRect(x: g2.midX, y: g2.maxY - 6, width: 18, height: 12))

        let g3 = CGRect(x: 84, y: 164, width: 42, height: 34)
        fillRounded(g3, radius: 5, color: CGColor(red: 0.24, green: 0.56, blue: 0.96, alpha: 1))
        ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.92))
        ctx.fill(CGRect(x: g3.midX - 4, y: g3.minY, width: 8, height: g3.height))

        // 3. Candy-apple red pickup body (facing right)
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

        // 4. Cab window with Santa driving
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
        fillRounded(CGRect(x: 239, y: 174, width: 49, height: 11), radius: 5.5, color: CGColor(red: 1, green: 1, blue: 1, alpha: 1))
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

        // 5. Roof snowplow beacon
        fillRounded(CGRect(x: 252, y: 211, width: 22, height: 10), radius: 3, color: CGColor(red: 0.22, green: 0.24, blue: 0.28, alpha: 1))
        fillRounded(CGRect(x: 255, y: 218, width: 16, height: 14), radius: 6, color: CGColor(red: 1.0, green: 0.72, blue: 0.12, alpha: 1))
        ctx.setFillColor(CGColor(red: 1.0, green: 0.94, blue: 0.65, alpha: 0.85))
        ctx.fillEllipse(in: CGRect(x: 259, y: 222, width: 8, height: 7))

        // 6. Lights & bumper
        fillRounded(CGRect(x: 410, y: 98, width: 15, height: 18), radius: 6, color: CGColor(red: 1.0, green: 0.96, blue: 0.76, alpha: 1))
        strokeRounded(CGRect(x: 410, y: 98, width: 15, height: 18), radius: 6, color: CGColor(red: 0.72, green: 0.74, blue: 0.80, alpha: 1), lineWidth: 2)
        fillRounded(CGRect(x: 52, y: 94, width: 10, height: 18), radius: 4, color: CGColor(red: 1.0, green: 0.25, blue: 0.22, alpha: 1))
        fillRounded(CGRect(x: 44, y: 54, width: 22, height: 14), radius: 5, color: CGColor(red: 0.82, green: 0.86, blue: 0.90, alpha: 1))

        // 7. Hydraulic snowplow arm & curved golden plow blade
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

        // 8. Winter tires & chrome rims
        for cx in [CGFloat(132), CGFloat(356)] {
            let cy: CGFloat = 54
            let outerR: CGFloat = 34
            let rimR: CGFloat = 19
            let hubR: CGFloat = 8

            ctx.setFillColor(CGColor(red: 0.10, green: 0.05, blue: 0.06, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: cx - outerR - 5, y: cy - outerR + 4, width: (outerR + 5) * 2, height: (outerR + 5) * 2))

            ctx.setFillColor(CGColor(red: 0.14, green: 0.15, blue: 0.18, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: cx - outerR, y: cy - outerR, width: outerR * 2, height: outerR * 2))
            ctx.setStrokeColor(CGColor(red: 0.28, green: 0.30, blue: 0.34, alpha: 1))
            ctx.setLineWidth(3)
            ctx.strokeEllipse(in: CGRect(x: cx - outerR + 3, y: cy - outerR + 3, width: (outerR - 3) * 2, height: (outerR - 3) * 2))

            ctx.setFillColor(CGColor(red: 0.82, green: 0.86, blue: 0.91, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: cx - rimR, y: cy - rimR, width: rimR * 2, height: rimR * 2))

            ctx.setFillColor(CGColor(red: 0.84, green: 0.14, blue: 0.18, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: cx - hubR, y: cy - hubR, width: hubR * 2, height: hubR * 2))
        }

        return ctx.makeImage()
    }
}
