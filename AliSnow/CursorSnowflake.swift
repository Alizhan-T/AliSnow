import CoreGraphics
import Metal
import simd

/// Data the cursor snowflake shader needs. Layout must match `SnowflakeUniforms` in SnowShaders.metal.
struct SnowflakeUniforms {
    /// Columns of the view → snowflake body rotation (inverse of the flake's orientation), w unused.
    var bodyFromView0: SIMD4<Float>
    var bodyFromView1: SIMD4<Float>
    var bodyFromView2: SIMD4<Float>
    var viewportSize: SIMD2<Float>
    var center: SIMD2<Float>
    var velocity: SIMD2<Float>
    var radius: Float
    var visibility: Float
    var speedFactor: Float
    var contrastSoftness: Float
    var time: Float
    var seed: Float
}

/// A large ice-crystal snowflake that floats after the mouse pointer.
///
/// All values are in drawable pixels (top-left origin), matching `WeatherUniforms`.
/// The flake glides on a soft spring, settling below and to the right of the pointer so it
/// never covers the click point. It spins slowly, leans into its motion (the shader turns the
/// lean into foreshortening and a flash of reflected light), bobs gently at rest, sheds a
/// little snow dust when it flies fast, and fades out when the pointer leaves this display.
struct CursorSnowflakeState {
    /// Snowflake radius (tip of an arm) in points.
    static let radiusPoints: Float = 13
    /// Where the flake settles relative to the pointer tip, in points.
    static let restOffsetPoints = SIMD2<Float>(24, 28)
    /// Fastest the flake can fly, in points per second.
    static let maxSpeedPoints: Float = 1800
    /// Spring stiffness (1/s²). Lower than a solid object: snowflakes drift.
    static let stiffness: Float = 42
    /// Largest lean into the motion, in radians.
    static let maxTilt: Float = 0.75
    /// Below this speed (points per second) the flake sheds no dust.
    static let dustSpeedThresholdPoints: Float = 320
    /// Dust grains per second at full speed.
    static let maxDustPerSecond: Float = 40

    /// Below this motion scale (e.g. macOS Reduce Motion) the flake switches to calm motion:
    /// no spring overshoot, idle wobble, vertical bob, or shed dust. Normal Eye Comfort keeps
    /// `motionScale >= 0.75`, so default settings keep the full snowflake animation.
    static let calmMotionThreshold: Float = 0.70

    private(set) var position: SIMD2<Float> = .zero
    private(set) var velocity: SIMD2<Float> = .zero
    /// Rotation around the view axis, radians.
    private(set) var spin: Float = 0
    /// Lean of the flake plane; its direction follows the motion.
    private(set) var tilt: SIMD2<Float> = .zero
    /// Seconds since the flake appeared; drives the idle bob and wobble.
    private(set) var age: Float = 0
    /// 0 = hidden, 1 = fully shown.
    private(set) var visibility: Float = 0
    private var dustAccumulator: Float = 0
    /// Random per-flake shape seed so every display gets its own crystal.
    let seed = Float.random(in: 0...97)

    var isVisible: Bool { visibility > 0.003 }

    /// The flake's orientation: maps body-space points to view space (x right, y down, z toward the viewer).
    var orientation: simd_quatf {
        let spinRotation = simd_quatf(angle: spin, axis: SIMD3<Float>(0, 0, 1))
        let amount = simd_length(tilt)
        guard amount > 0.0001 else { return spinRotation }
        let axis = SIMD3<Float>(-tilt.y, tilt.x, 0) / amount
        return simd_normalize(simd_quatf(angle: amount, axis: axis) * spinRotation)
    }

    /// Advances the simulation.
    /// - Parameters:
    ///   - cursor: Pointer position on this display in pixels, or nil when the pointer is elsewhere.
    ///   - deltaTime: Frame time in seconds.
    ///   - scale: Backing scale factor (points → pixels).
    ///   - motionScale: Below `calmMotionThreshold` (e.g. Reduce Motion) removes overshoot,
    ///     idle wobble, vertical bob, snow dust and most of the spin.
    mutating func step(cursor: SIMD2<Float>?, deltaTime: Float, scale: Float, motionScale: Float = 1) {
        let dt = min(max(deltaTime, 0), 1.0 / 20.0)
        guard dt > 0 else { return }
        let s = max(scale, 1)
        let clampedMotion = min(max(motionScale, 0.25), 1)
        let calm = clampedMotion < Self.calmMotionThreshold

        guard let cursor else {
            // Pointer left this display: drift to a stop while fading out.
            velocity *= exp(-5 * dt)
            position += velocity * dt
            turn(deltaTime: dt, scale: s, motionScale: clampedMotion, calm: calm)
            visibility = max(0, visibility - dt * 4)
            return
        }

        let target = cursor + Self.restOffsetPoints * s
        if !isVisible {
            // Appear next to the pointer instead of flying in from where it was last seen.
            position = target
            velocity = .zero
            tilt = .zero
            dustAccumulator = 0
        }
        visibility = min(1, visibility + dt * 4)

        let dampingRatio: Float = calm ? 1.0 : 0.72
        let k = Self.stiffness
        let c = 2 * dampingRatio * k.squareRoot()

        // Two half steps keep the spring stable at 30 FPS and on long frames.
        let half = dt * 0.5
        for _ in 0..<2 {
            let acceleration = (target - position) * k - velocity * c
            velocity += acceleration * half
            let speed = simd_length(velocity)
            let maxSpeed = Self.maxSpeedPoints * s
            if speed > maxSpeed { velocity *= maxSpeed / speed }
            position += velocity * half
        }

        turn(deltaTime: dt, scale: s, motionScale: clampedMotion, calm: calm)
    }

    private mutating func turn(deltaTime dt: Float, scale s: Float, motionScale: Float, calm: Bool) {
        age += dt
        let speedPoints = velocity / s

        // Slow idle spin, faster when flying sideways (like a leaf catching air).
        let spinRate: Float = calm ? 0.12 : (0.45 + speedPoints.x / 520) * motionScale
        spin = (spin + spinRate * dt).truncatingRemainder(dividingBy: 2 * .pi)

        // Lean into the motion, plus a gentle floating wobble at rest.
        var targetTilt = speedPoints / Self.maxSpeedPoints * 2.2
        let lean = simd_length(targetTilt)
        if lean > Self.maxTilt { targetTilt *= Self.maxTilt / lean }
        if !calm {
            targetTilt += SIMD2<Float>(sin(age * 0.9), cos(age * 0.7)) * (0.22 * motionScale)
        }
        tilt += (targetTilt - tilt) * min(1, dt * 6)
    }

    mutating func reset() {
        velocity = .zero
        visibility = 0
        dustAccumulator = 0
    }

    /// 0 at rest, up to 1 at full speed.
    func speedFactor(scale: Float) -> Float {
        min(1, simd_length(velocity) / (Self.maxSpeedPoints * max(scale, 1)) * 1.6)
    }

    /// Small up-and-down float applied when drawing (not to the physics), in pixels.
    func bobOffset(scale: Float, motionScale: Float = 1) -> SIMD2<Float> {
        let clampedMotion = min(max(motionScale, 0.25), 1)
        guard clampedMotion >= Self.calmMotionThreshold else { return .zero }
        return SIMD2<Float>(0, sin(age * 1.7) * 2.5 * max(scale, 1) * clampedMotion)
    }

    /// How many dust grains the flake sheds this frame. Fractions carry over between frames,
    /// so the rate does not depend on the frame rate.
    mutating func dustToShed(deltaTime: Float, scale: Float, motionScale: Float = 1) -> Int {
        let clampedMotion = min(max(motionScale, 0.25), 1)
        guard isVisible, clampedMotion >= Self.calmMotionThreshold else {
            dustAccumulator = 0
            return 0
        }
        let speed = simd_length(velocity) / max(scale, 1)
        let threshold = Self.dustSpeedThresholdPoints
        guard speed > threshold else {
            dustAccumulator = 0
            return 0
        }
        let t = min(1, (speed - threshold) / (Self.maxSpeedPoints * 0.5 - threshold))
        dustAccumulator += Self.maxDustPerSecond * t * clampedMotion * min(max(deltaTime, 0), 1.0 / 20.0)
        let count = Int(dustAccumulator)
        dustAccumulator -= Float(count)
        return min(count, 4)
    }

    /// A point on the trailing edge of the flake where dust drifts off, in pixels.
    func dustOrigin(scale: Float) -> SIMD2<Float> {
        let radius = Self.radiusPoints * max(scale, 1)
        let speed = simd_length(velocity)
        let back = speed > 0.001 ? -velocity / speed : SIMD2<Float>(0, 0)
        return position + back * radius * 0.6
    }

    func uniforms(
        viewportSize: SIMD2<Float>,
        scale: Float,
        contrastSoftness: Float,
        time: Float,
        motionScale: Float = 1
    ) -> SnowflakeUniforms {
        let bodyFromView = simd_matrix3x3(orientation.inverse)
        return SnowflakeUniforms(
            bodyFromView0: SIMD4<Float>(bodyFromView.columns.0, 0),
            bodyFromView1: SIMD4<Float>(bodyFromView.columns.1, 0),
            bodyFromView2: SIMD4<Float>(bodyFromView.columns.2, 0),
            viewportSize: viewportSize,
            center: position + bobOffset(scale: scale, motionScale: motionScale),
            velocity: velocity,
            radius: Self.radiusPoints * max(scale, 1),
            visibility: visibility,
            speedFactor: speedFactor(scale: scale),
            contrastSoftness: contrastSoftness,
            time: time,
            seed: seed
        )
    }
}

/// Data the seasonal cursor shader needs. Layout must match `FestiveCursorUniforms` in SnowShaders.metal.
struct FestiveCursorUniforms {
    var viewportSize: SIMD2<Float>
    var pointer: SIMD2<Float>
    var hatSize: SIMD2<Float>
    var tiltAngle: Float
    var visibility: Float
    var time: Float
    var contrastSoftness: Float
    var backingScale: Float
    var speedFactor: Float
    var weatherMode: UInt32
    var pad: UInt32 = 0
}

enum SeasonalCursorTheme: Hashable, CaseIterable, Sendable {
    case santaHat
    case rainUmbrella
    case stormUmbrella
    case sakuraBlossom
    case autumnLeaf
    case firefliesMoon

    static func forMode(_ mode: WeatherMode) -> SeasonalCursorTheme {
        switch mode {
        case .snow, .blizzard: return .santaHat
        case .rain: return .rainUmbrella
        case .storm: return .stormUmbrella
        case .sakura: return .sakuraBlossom
        case .autumn: return .autumnLeaf
        case .fireflies: return .firefliesMoon
        }
    }

    var sizePoints: SIMD2<Float> {
        switch self {
        case .santaHat: return SIMD2<Float>(23, 23)
        case .rainUmbrella, .stormUmbrella: return SIMD2<Float>(26, 26)
        case .sakuraBlossom: return SIMD2<Float>(22, 22)
        case .autumnLeaf: return SIMD2<Float>(23, 23)
        case .firefliesMoon: return SIMD2<Float>(22, 22)
        }
    }
}

/// Controls the seasonal cursor overlay (Santa hat, mini umbrella, sakura, maple leaf, moon)
/// and continuous weather-matched trail emission directly from the pointer.
struct FestiveCursorState {
    static let hatWidthPoints: Float = 23
    static let hatHeightPoints: Float = 23
    static let maxTiltRadians: Float = 0.24
    static let idleSnowRatePerSecond: Float = 5.5
    static let maxMovingSnowRatePerSecond: Float = 48
    static let idleSparkleRatePerSecond: Float = 1.6
    static let maxMovingSparkleRatePerSecond: Float = 13

    private(set) var pointer: SIMD2<Float> = .zero
    private(set) var previousPointer: SIMD2<Float> = .zero
    private(set) var hasPreviousPointer: Bool = false
    private(set) var velocity: SIMD2<Float> = .zero
    private(set) var tiltAngle: Float = 0
    private(set) var visibility: Float = 0
    private(set) var hatVisibility: Float = 0
    private var snowAccumulator: Float = 0
    private var sparkleAccumulator: Float = 0

    var isVisible: Bool { visibility > 0.003 }
    var isHatVisible: Bool { hatVisibility > 0.003 }

    mutating func step(cursor: SIMD2<Float>?, showHat: Bool = true, deltaTime: Float, scale: Float, motionScale: Float = 1) {
        let dt = min(max(deltaTime, 0), 1.0 / 20.0)
        guard dt > 0 else { return }
        let s = max(scale, 1)
        let clampedMotion = min(max(motionScale, 0.25), 1)
        let calm = clampedMotion < CursorSnowflakeState.calmMotionThreshold

        guard let cursor else {
            hasPreviousPointer = false
            velocity *= exp(-8 * dt)
            tiltAngle += (0 - tiltAngle) * min(1, dt * 8)
            visibility = max(0, visibility - dt * 5)
            hatVisibility = max(0, hatVisibility - dt * 5)
            snowAccumulator = 0
            sparkleAccumulator = 0
            return
        }

        if !hasPreviousPointer || !isVisible {
            previousPointer = cursor
            pointer = cursor
            hasPreviousPointer = true
            velocity = .zero
        } else {
            previousPointer = pointer
            pointer = cursor
            let instantVel = (cursor - previousPointer) / max(dt, 0.001)
            let speed = simd_length(instantVel)
            let maxVel = 2200 * s
            let clampedVel = speed > maxVel ? instantVel * (maxVel / speed) : instantVel
            velocity += (clampedVel - velocity) * min(1, dt * 14)
        }

        visibility = min(1, visibility + dt * 6)
        hatVisibility = showHat ? min(1, hatVisibility + dt * 6) : max(0, hatVisibility - dt * 6)

        let targetTilt: Float
        if calm {
            targetTilt = 0
        } else {
            let vxPoints = velocity.x / s
            targetTilt = max(-Self.maxTiltRadians, min(Self.maxTiltRadians, vxPoints / 950 * Self.maxTiltRadians))
        }
        tiltAngle += (targetTilt - tiltAngle) * min(1, dt * 10)
    }

    mutating func reset() {
        hasPreviousPointer = false
        velocity = .zero
        tiltAngle = 0
        visibility = 0
        hatVisibility = 0
        snowAccumulator = 0
        sparkleAccumulator = 0
    }

    func speedFactor(scale: Float) -> Float {
        min(1, simd_length(velocity) / (900 * max(scale, 1)))
    }

    /// Emits a gentle snow flurry even at rest and ramps into a rich snow ribbon as the cursor moves.
    mutating func snowFlakesToEmit(deltaTime: Float, scale: Float, motionScale: Float = 1) -> Int {
        let clampedMotion = min(max(motionScale, 0.25), 1)
        guard isVisible, clampedMotion >= CursorSnowflakeState.calmMotionThreshold else {
            snowAccumulator = 0
            return 0
        }
        let dt = min(max(deltaTime, 0), 1.0 / 20.0)
        guard dt > 0 else { return 0 }
        let s = max(scale, 1)
        let stepPoints = hasPreviousPointer ? simd_length(pointer - previousPointer) / s : 0
        let speedNorm = max(speedFactor(scale: s), min(1, stepPoints / 42))
        let rate = Self.idleSnowRatePerSecond + (Self.maxMovingSnowRatePerSecond - Self.idleSnowRatePerSecond) * speedNorm
        snowAccumulator += rate * clampedMotion * dt
        let count = Int(snowAccumulator)
        snowAccumulator -= Float(count)
        return min(count, 8)
    }

    /// Emits warm golden/holiday twinkle sparkles along the New Year cursor.
    mutating func festiveSparklesToEmit(deltaTime: Float, scale: Float, motionScale: Float = 1) -> Int {
        let clampedMotion = min(max(motionScale, 0.25), 1)
        guard isVisible, clampedMotion >= CursorSnowflakeState.calmMotionThreshold else {
            sparkleAccumulator = 0
            return 0
        }
        let dt = min(max(deltaTime, 0), 1.0 / 20.0)
        guard dt > 0 else { return 0 }
        let speedNorm = speedFactor(scale: scale)
        let rate = Self.idleSparkleRatePerSecond + (Self.maxMovingSparkleRatePerSecond - Self.idleSparkleRatePerSecond) * speedNorm
        sparkleAccumulator += rate * clampedMotion * dt
        let count = Int(sparkleAccumulator)
        sparkleAccumulator -= Float(count)
        return min(count, 4)
    }

    func uniforms(
        viewportSize: SIMD2<Float>,
        scale: Float,
        contrastSoftness: Float,
        time: Float,
        weatherMode: WeatherMode = .snow
    ) -> FestiveCursorUniforms {
        let s = max(scale, 1)
        let themeSize = SeasonalCursorTheme.forMode(weatherMode).sizePoints
        return FestiveCursorUniforms(
            viewportSize: viewportSize,
            pointer: pointer,
            hatSize: themeSize * s,
            tiltAngle: tiltAngle,
            visibility: hatVisibility,
            time: time,
            contrastSoftness: contrastSoftness,
            backingScale: s,
            speedFactor: speedFactor(scale: s),
            weatherMode: weatherMode.shaderIndex
        )
    }
}

enum FestiveCursorSprite {
    static func makeTexture(device: MTLDevice, theme: SeasonalCursorTheme = .santaHat) -> MTLTexture? {
        guard let cgImage = renderImage(for: theme, size: 256) else {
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

    static func renderImage(for theme: SeasonalCursorTheme, size: Int = 256) -> CGImage? {
        switch theme {
        case .santaHat: return renderSantaHatImage(size: size)
        case .rainUmbrella: return renderUmbrellaImage(storm: false, size: size)
        case .stormUmbrella: return renderUmbrellaImage(storm: true, size: size)
        case .sakuraBlossom: return renderSakuraImage(size: size)
        case .autumnLeaf: return renderAutumnLeafImage(size: size)
        case .firefliesMoon: return renderFirefliesMoonImage(size: size)
        }
    }

    /// Renders a crisp festive Santa hat with velvet red cap, fluffy fur trim, emerald holly sprig, and pom-pom.
    static func renderSantaHatImage(size: Int = 256) -> CGImage? {
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        let scale = CGFloat(size) / 256.0
        ctx.scaleBy(x: scale, y: scale)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.interpolationQuality = .high

        // Subtle jaunty tilt so the hat sits naturally atop the angled macOS arrow cursor.
        ctx.translateBy(x: 112, y: 116)
        ctx.rotate(by: -0.14)
        ctx.translateBy(x: -112, y: -116)

        // 1. Soft contact shadow under the fur brim
        ctx.saveGState()
        ctx.setFillColor(CGColor(red: 0.04, green: 0.06, blue: 0.14, alpha: 0.24))
        ctx.fillEllipse(in: CGRect(x: 26, y: 40, width: 158, height: 24))
        ctx.restoreGState()

        // 2. Velvet candy-red Santa cap body curving up and drooping to the right
        let capPath = CGMutablePath()
        capPath.move(to: CGPoint(x: 34, y: 74))
        capPath.addCurve(
            to: CGPoint(x: 120, y: 214),
            control1: CGPoint(x: 34, y: 158),
            control2: CGPoint(x: 72, y: 218)
        )
        capPath.addCurve(
            to: CGPoint(x: 214, y: 138),
            control1: CGPoint(x: 168, y: 210),
            control2: CGPoint(x: 212, y: 184)
        )
        capPath.addQuadCurve(to: CGPoint(x: 196, y: 122), control: CGPoint(x: 212, y: 124))
        capPath.addCurve(
            to: CGPoint(x: 152, y: 154),
            control1: CGPoint(x: 184, y: 146),
            control2: CGPoint(x: 168, y: 160)
        )
        capPath.addCurve(
            to: CGPoint(x: 174, y: 74),
            control1: CGPoint(x: 164, y: 130),
            control2: CGPoint(x: 176, y: 102)
        )
        capPath.closeSubpath()

        ctx.saveGState()
        ctx.addPath(capPath)
        ctx.clip()
        let redColors = [
            CGColor(red: 0.99, green: 0.28, blue: 0.26, alpha: 1),
            CGColor(red: 0.86, green: 0.10, blue: 0.15, alpha: 1),
            CGColor(red: 0.56, green: 0.04, blue: 0.09, alpha: 1)
        ] as CFArray
        if let grad = CGGradient(colorsSpace: cs, colors: redColors, locations: [0.0, 0.56, 1.0]) {
            ctx.drawLinearGradient(
                grad,
                start: CGPoint(x: 70, y: 216),
                end: CGPoint(x: 178, y: 72),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }
        // Soft velvety radial sheen along the upper-left curve
        let sheenColors = [
            CGColor(red: 1.0, green: 0.90, blue: 0.86, alpha: 0.34),
            CGColor(red: 1.0, green: 0.80, blue: 0.78, alpha: 0.0)
        ] as CFArray
        if let sheen = CGGradient(colorsSpace: cs, colors: sheenColors, locations: [0.0, 1.0]) {
            ctx.drawRadialGradient(
                sheen,
                startCenter: CGPoint(x: 92, y: 178),
                startRadius: 0,
                endCenter: CGPoint(x: 102, y: 168),
                endRadius: 68,
                options: [.drawsBeforeStartLocation]
            )
        }
        // Soft radial fold shadow beneath the drooping tail
        let creaseColors = [
            CGColor(red: 0.30, green: 0.01, blue: 0.04, alpha: 0.42),
            CGColor(red: 0.30, green: 0.01, blue: 0.04, alpha: 0.0)
        ] as CFArray
        if let crease = CGGradient(colorsSpace: cs, colors: creaseColors, locations: [0.0, 1.0]) {
            ctx.drawRadialGradient(
                crease,
                startCenter: CGPoint(x: 160, y: 140),
                startRadius: 0,
                endCenter: CGPoint(x: 152, y: 132),
                endRadius: 42,
                options: [.drawsBeforeStartLocation]
            )
        }
        ctx.restoreGState()

        ctx.addPath(capPath)
        ctx.setStrokeColor(CGColor(red: 0.42, green: 0.03, blue: 0.07, alpha: 0.92))
        ctx.setLineWidth(4.5)
        ctx.setLineJoin(.round)
        ctx.strokePath()

        // 3. Fluffy snow-white pom-pom at the drooping right tip
        let pomCenter = CGPoint(x: 210, y: 124)
        let pomPath = CGMutablePath()
        let pomBumps: [(CGFloat, CGFloat, CGFloat)] = [
            (0, 0, 22), (-12, 8, 13), (12, 7, 13), (-11, -9, 13), (11, -9, 13), (0, 14, 12), (0, -14, 12)
        ]
        for (dx, dy, r) in pomBumps {
            pomPath.addEllipse(in: CGRect(x: pomCenter.x + dx - r, y: pomCenter.y + dy - r, width: r * 2, height: r * 2))
        }
        // Soft cool rim stroke so the pom-pom stays crisp on bright white windows
        ctx.saveGState()
        ctx.setFillColor(CGColor(red: 0.62, green: 0.72, blue: 0.86, alpha: 0.88))
        for (dx, dy, r) in pomBumps {
            let sr = r + 3.2
            ctx.fillEllipse(in: CGRect(x: pomCenter.x + dx - sr, y: pomCenter.y + dy - sr, width: sr * 2, height: sr * 2))
        }
        ctx.setFillColor(CGColor(red: 0.94, green: 0.97, blue: 1.0, alpha: 1))
        ctx.addPath(pomPath)
        ctx.fillPath()
        ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.96))
        ctx.fillEllipse(in: CGRect(x: pomCenter.x - 16, y: pomCenter.y - 8, width: 28, height: 24))
        ctx.restoreGState()

        // 4. Fluffy white fur brim along the base
        let brimPuffs: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
            (40, 68, 24, 21),
            (66, 72, 26, 23),
            (96, 74, 28, 24),
            (128, 74, 28, 24),
            (156, 71, 25, 22),
            (176, 66, 21, 19)
        ]
        ctx.saveGState()
        // Outer soft frost-blue border for legibility on light backgrounds
        ctx.setFillColor(CGColor(red: 0.60, green: 0.70, blue: 0.84, alpha: 0.90))
        for (x, y, rx, ry) in brimPuffs {
            ctx.fillEllipse(in: CGRect(x: x - rx - 3.2, y: y - ry - 3.2, width: (rx + 3.2) * 2, height: (ry + 3.2) * 2))
        }
        // Lower cool-white fur tone
        ctx.setFillColor(CGColor(red: 0.89, green: 0.93, blue: 0.98, alpha: 1))
        for (x, y, rx, ry) in brimPuffs {
            ctx.fillEllipse(in: CGRect(x: x - rx, y: y - ry, width: rx * 2, height: ry * 2))
        }
        // Bright snowy top puffs
        ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1))
        for (x, y, rx, ry) in brimPuffs {
            ctx.fillEllipse(in: CGRect(x: x - rx * 0.86, y: y - ry * 0.62 + 3.5, width: rx * 1.72, height: ry * 1.48))
        }
        ctx.restoreGState()

        // 5. Festive holly leaves + golden/ruby berries tucked on the left brim
        func drawHollyLeaf(origin: CGPoint, angle: CGFloat, length: CGFloat, width: CGFloat) {
            ctx.saveGState()
            ctx.translateBy(x: origin.x, y: origin.y)
            ctx.rotate(by: angle)
            let leaf = CGMutablePath()
            leaf.move(to: .zero)
            leaf.addQuadCurve(to: CGPoint(x: length, y: 0), control: CGPoint(x: length * 0.48, y: width))
            leaf.addQuadCurve(to: .zero, control: CGPoint(x: length * 0.48, y: -width))
            leaf.closeSubpath()
            ctx.addPath(leaf)
            ctx.setFillColor(CGColor(red: 0.10, green: 0.56, blue: 0.28, alpha: 1))
            ctx.fillPath()
            ctx.addPath(leaf)
            ctx.setStrokeColor(CGColor(red: 0.05, green: 0.34, blue: 0.16, alpha: 0.95))
            ctx.setLineWidth(2.4)
            ctx.strokePath()
            ctx.restoreGState()
        }

        drawHollyLeaf(origin: CGPoint(x: 62, y: 78), angle: 2.35, length: 34, width: 15)
        drawHollyLeaf(origin: CGPoint(x: 64, y: 80), angle: 0.55, length: 32, width: 14)

        let berries: [(CGFloat, CGFloat, CGFloat)] = [
            (58, 78, 6.2), (69, 82, 6.0), (64, 71, 5.8)
        ]
        for (bx, by, br) in berries {
            ctx.setFillColor(CGColor(red: 0.94, green: 0.14, blue: 0.18, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: bx - br, y: by - br, width: br * 2, height: br * 2))
            ctx.setFillColor(CGColor(red: 1.0, green: 0.88, blue: 0.65, alpha: 0.9))
            ctx.fillEllipse(in: CGRect(x: bx - br * 0.45, y: by + br * 0.1, width: br * 0.65, height: br * 0.65))
        }

        return ctx.makeImage()
    }

    /// Renders a sleek mini umbrella for Rain (sky blue) or Storm (deep indigo with lightning accent).
    static func renderUmbrellaImage(storm: Bool, size: Int = 256) -> CGImage? {
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        let scale = CGFloat(size) / 256.0
        ctx.scaleBy(x: scale, y: scale)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.interpolationQuality = .high

        // Slight protective tilt against falling rain
        ctx.translateBy(x: 118, y: 120)
        ctx.rotate(by: storm ? -0.18 : -0.12)
        ctx.translateBy(x: -118, y: -120)

        let centerX: CGFloat = 118

        // 1. Top spike ferrule + slender metallic shaft + curved J-handle
        let shaftStroke = storm
            ? CGColor(red: 0.72, green: 0.78, blue: 0.94, alpha: 1)
            : CGColor(red: 0.76, green: 0.84, blue: 0.92, alpha: 1)
        ctx.setStrokeColor(CGColor(red: 0.12, green: 0.16, blue: 0.28, alpha: 0.9))
        ctx.setLineWidth(11)
        ctx.setLineCap(.round)
        ctx.move(to: CGPoint(x: centerX, y: 232))
        ctx.addLine(to: CGPoint(x: centerX, y: 60))
        ctx.strokePath()

        ctx.setStrokeColor(shaftStroke)
        ctx.setLineWidth(6.5)
        ctx.move(to: CGPoint(x: centerX, y: 231))
        ctx.addLine(to: CGPoint(x: centerX, y: 66))
        ctx.strokePath()

        // Curved J-handle at the bottom
        let handle = CGMutablePath()
        handle.move(to: CGPoint(x: centerX, y: 74))
        handle.addLine(to: CGPoint(x: centerX, y: 48))
        handle.addArc(center: CGPoint(x: centerX - 18, y: 48), radius: 18, startAngle: 0, endAngle: .pi, clockwise: true)
        ctx.addPath(handle)
        ctx.setStrokeColor(CGColor(red: 0.20, green: 0.10, blue: 0.06, alpha: 0.95))
        ctx.setLineWidth(14)
        ctx.setLineCap(.round)
        ctx.strokePath()

        ctx.addPath(handle)
        ctx.setStrokeColor(storm
            ? CGColor(red: 0.36, green: 0.38, blue: 0.56, alpha: 1)
            : CGColor(red: 0.76, green: 0.45, blue: 0.22, alpha: 1))
        ctx.setLineWidth(8.5)
        ctx.strokePath()

        // 2. Domed scalloped canopy
        let canopy = CGMutablePath()
        canopy.move(to: CGPoint(x: 24, y: 128))
        canopy.addCurve(
            to: CGPoint(x: centerX, y: 218),
            control1: CGPoint(x: 26, y: 184),
            control2: CGPoint(x: 68, y: 218)
        )
        canopy.addCurve(
            to: CGPoint(x: 212, y: 128),
            control1: CGPoint(x: 168, y: 218),
            control2: CGPoint(x: 210, y: 184)
        )
        // Four gentle scallops across the bottom rim
        canopy.addQuadCurve(to: CGPoint(x: 165, y: 128), control: CGPoint(x: 188, y: 142))
        canopy.addQuadCurve(to: CGPoint(x: centerX, y: 128), control: CGPoint(x: 142, y: 144))
        canopy.addQuadCurve(to: CGPoint(x: 71, y: 128), control: CGPoint(x: 94, y: 144))
        canopy.addQuadCurve(to: CGPoint(x: 24, y: 128), control: CGPoint(x: 48, y: 142))
        canopy.closeSubpath()

        ctx.saveGState()
        ctx.addPath(canopy)
        ctx.clip()
        let canopyColors: CFArray = storm
            ? [
                CGColor(red: 0.48, green: 0.44, blue: 0.98, alpha: 1),
                CGColor(red: 0.25, green: 0.23, blue: 0.68, alpha: 1),
                CGColor(red: 0.13, green: 0.12, blue: 0.36, alpha: 1)
            ] as CFArray
            : [
                CGColor(red: 0.40, green: 0.82, blue: 1.0, alpha: 1),
                CGColor(red: 0.16, green: 0.56, blue: 0.96, alpha: 1),
                CGColor(red: 0.08, green: 0.34, blue: 0.74, alpha: 1)
            ] as CFArray
        if let grad = CGGradient(colorsSpace: cs, colors: canopyColors, locations: [0.0, 0.55, 1.0]) {
            ctx.drawLinearGradient(
                grad,
                start: CGPoint(x: 68, y: 220),
                end: CGPoint(x: 168, y: 124),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }

        // Subtle panel contrast for the inner ribs
        let midPanel = CGMutablePath()
        midPanel.move(to: CGPoint(x: centerX, y: 218))
        midPanel.addQuadCurve(to: CGPoint(x: 71, y: 128), control: CGPoint(x: 84, y: 178))
        midPanel.addQuadCurve(to: CGPoint(x: centerX, y: 128), control: CGPoint(x: 94, y: 144))
        midPanel.closeSubpath()
        ctx.addPath(midPanel)
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.12))
        ctx.fillPath()

        // Smooth radial wet-dome specular highlight
        let glossColors = [
            CGColor(red: 1, green: 1, blue: 1, alpha: 0.42),
            CGColor(red: 1, green: 1, blue: 1, alpha: 0.0)
        ] as CFArray
        if let gloss = CGGradient(colorsSpace: cs, colors: glossColors, locations: [0, 1]) {
            ctx.drawRadialGradient(
                gloss,
                startCenter: CGPoint(x: 84, y: 186),
                startRadius: 0,
                endCenter: CGPoint(x: 94, y: 176),
                endRadius: 58,
                options: [.drawsBeforeStartLocation]
            )
        }

        // Rib lines curving from top crown to scallop joints
        ctx.setStrokeColor(CGColor(red: 0.92, green: 0.97, blue: 1.0, alpha: 0.55))
        ctx.setLineWidth(3.2)
        for (endX, ctrlX) in [(CGFloat(71), CGFloat(84)), (centerX, centerX), (CGFloat(165), CGFloat(152))] {
            ctx.move(to: CGPoint(x: centerX, y: 216))
            ctx.addQuadCurve(to: CGPoint(x: endX, y: 128), control: CGPoint(x: ctrlX, y: 176))
            ctx.strokePath()
        }

        // Small electric gold lightning emblem in Storm mode
        if storm {
            let bolt = CGMutablePath()
            bolt.move(to: CGPoint(x: 158, y: 186))
            bolt.addLine(to: CGPoint(x: 140, y: 162))
            bolt.addLine(to: CGPoint(x: 152, y: 162))
            bolt.addLine(to: CGPoint(x: 138, y: 140))
            bolt.addLine(to: CGPoint(x: 164, y: 167))
            bolt.addLine(to: CGPoint(x: 151, y: 167))
            bolt.closeSubpath()
            ctx.addPath(bolt)
            ctx.setFillColor(CGColor(red: 1.0, green: 0.92, blue: 0.42, alpha: 0.96))
            ctx.fillPath()
        }
        ctx.restoreGState()

        ctx.addPath(canopy)
        ctx.setStrokeColor(storm
            ? CGColor(red: 0.08, green: 0.07, blue: 0.24, alpha: 0.95)
            : CGColor(red: 0.05, green: 0.22, blue: 0.50, alpha: 0.92))
        ctx.setLineWidth(4.5)
        ctx.setLineJoin(.round)
        ctx.strokePath()

        return ctx.makeImage()
    }

    /// Renders a crisp 5-petal cherry blossom with a fresh green leaf and golden stamens for Sakura mode.
    static func renderSakuraImage(size: Int = 256) -> CGImage? {
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        let scale = CGFloat(size) / 256.0
        ctx.scaleBy(x: scale, y: scale)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.interpolationQuality = .high

        let center = CGPoint(x: 126, y: 136)

        // 1. Fresh spring leaf peeking out behind the lower-left petals
        ctx.saveGState()
        ctx.translateBy(x: 92, y: 94)
        ctx.rotate(by: 2.55)
        let leaf = CGMutablePath()
        leaf.move(to: .zero)
        leaf.addQuadCurve(to: CGPoint(x: 84, y: 0), control: CGPoint(x: 42, y: 30))
        leaf.addQuadCurve(to: .zero, control: CGPoint(x: 42, y: -30))
        leaf.closeSubpath()
        ctx.addPath(leaf)
        ctx.setFillColor(CGColor(red: 0.24, green: 0.68, blue: 0.38, alpha: 1))
        ctx.fillPath()
        ctx.addPath(leaf)
        ctx.setStrokeColor(CGColor(red: 0.12, green: 0.42, blue: 0.22, alpha: 0.92))
        ctx.setLineWidth(3.5)
        ctx.strokePath()
        ctx.move(to: CGPoint(x: 6, y: 0))
        ctx.addLine(to: CGPoint(x: 64, y: 0))
        ctx.setStrokeColor(CGColor(red: 0.72, green: 0.94, blue: 0.76, alpha: 0.75))
        ctx.setLineWidth(2.4)
        ctx.strokePath()
        ctx.restoreGState()

        // 2. Five notched cherry blossom petals around center
        let petalColors = [
            CGColor(red: 0.96, green: 0.46, blue: 0.67, alpha: 1),
            CGColor(red: 1.0, green: 0.78, blue: 0.87, alpha: 1),
            CGColor(red: 1.0, green: 0.95, blue: 0.98, alpha: 1)
        ] as CFArray
        let petalGrad = CGGradient(colorsSpace: cs, colors: petalColors, locations: [0.0, 0.52, 1.0])

        for i in 0..<5 {
            let angle = CGFloat(i) * (2.0 * .pi / 5.0) + 0.3
            ctx.saveGState()
            ctx.translateBy(x: center.x, y: center.y)
            ctx.rotate(by: angle)

            let petal = CGMutablePath()
            petal.move(to: .zero)
            petal.addCurve(
                to: CGPoint(x: 13, y: 84),
                control1: CGPoint(x: 34, y: 24),
                control2: CGPoint(x: 42, y: 68)
            )
            // Classic sakura petal notch at the tip
            petal.addLine(to: CGPoint(x: 0, y: 71))
            petal.addLine(to: CGPoint(x: -13, y: 84))
            petal.addCurve(
                to: .zero,
                control1: CGPoint(x: -42, y: 68),
                control2: CGPoint(x: -34, y: 24)
            )
            petal.closeSubpath()

            ctx.saveGState()
            ctx.addPath(petal)
            ctx.clip()
            if let petalGrad {
                ctx.drawLinearGradient(
                    petalGrad,
                    start: .zero,
                    end: CGPoint(x: 0, y: 86),
                    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
                )
            }
            ctx.restoreGState()

            ctx.addPath(petal)
            ctx.setStrokeColor(CGColor(red: 0.78, green: 0.28, blue: 0.48, alpha: 0.78))
            ctx.setLineWidth(3.2)
            ctx.setLineJoin(.round)
            ctx.strokePath()
            ctx.restoreGState()
        }

        // 3. Rosy center + golden stamens
        ctx.setFillColor(CGColor(red: 0.92, green: 0.30, blue: 0.54, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: center.x - 16, y: center.y - 16, width: 32, height: 32))
        for i in 0..<8 {
            let a = CGFloat(i) * (.pi / 4.0) + 0.2
            let tip = CGPoint(x: center.x + cos(a) * 26, y: center.y + sin(a) * 26)
            ctx.setStrokeColor(CGColor(red: 1.0, green: 0.88, blue: 0.50, alpha: 0.95))
            ctx.setLineWidth(2.4)
            ctx.move(to: center)
            ctx.addLine(to: tip)
            ctx.strokePath()
            ctx.setFillColor(CGColor(red: 1.0, green: 0.86, blue: 0.30, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: tip.x - 4.5, y: tip.y - 4.5, width: 9, height: 9))
        }
        ctx.setFillColor(CGColor(red: 1.0, green: 0.94, blue: 0.64, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: center.x - 8, y: center.y - 8, width: 16, height: 16))

        return ctx.makeImage()
    }

    /// Renders a warm golden-to-crimson autumn maple leaf with veins and slender stem.
    static func renderAutumnLeafImage(size: Int = 256) -> CGImage? {
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        let scale = CGFloat(size) / 256.0
        ctx.scaleBy(x: scale, y: scale)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.interpolationQuality = .high

        ctx.translateBy(x: 124, y: 128)
        ctx.rotate(by: -0.18)
        ctx.translateBy(x: -124, y: -128)

        // 1. Curved woody leaf stem anchored at bottom-left
        let stem = CGMutablePath()
        stem.move(to: CGPoint(x: 124, y: 92))
        stem.addQuadCurve(to: CGPoint(x: 98, y: 40), control: CGPoint(x: 118, y: 60))
        ctx.addPath(stem)
        ctx.setStrokeColor(CGColor(red: 0.42, green: 0.16, blue: 0.08, alpha: 0.96))
        ctx.setLineWidth(9)
        ctx.setLineCap(.round)
        ctx.strokePath()

        // 2. Five-lobe maple leaf silhouette
        let pts: [CGPoint] = [
            CGPoint(x: 124, y: 86),
            CGPoint(x: 84, y: 74),
            CGPoint(x: 90, y: 96),
            CGPoint(x: 34, y: 118),
            CGPoint(x: 64, y: 140),
            CGPoint(x: 48, y: 166),
            CGPoint(x: 92, y: 160),
            CGPoint(x: 90, y: 194),
            CGPoint(x: 108, y: 184),
            CGPoint(x: 124, y: 230),
            CGPoint(x: 140, y: 184),
            CGPoint(x: 158, y: 194),
            CGPoint(x: 156, y: 160),
            CGPoint(x: 200, y: 166),
            CGPoint(x: 184, y: 140),
            CGPoint(x: 214, y: 118),
            CGPoint(x: 158, y: 96),
            CGPoint(x: 164, y: 74)
        ]
        let leaf = CGMutablePath()
        leaf.move(to: pts[0])
        for p in pts.dropFirst() {
            leaf.addLine(to: p)
        }
        leaf.closeSubpath()

        ctx.saveGState()
        ctx.addPath(leaf)
        ctx.clip()
        let autumnColors = [
            CGColor(red: 1.0, green: 0.80, blue: 0.22, alpha: 1),
            CGColor(red: 0.95, green: 0.44, blue: 0.14, alpha: 1),
            CGColor(red: 0.72, green: 0.15, blue: 0.12, alpha: 1)
        ] as CFArray
        if let grad = CGGradient(colorsSpace: cs, colors: autumnColors, locations: [0.0, 0.52, 1.0]) {
            ctx.drawLinearGradient(
                grad,
                start: CGPoint(x: 124, y: 230),
                end: CGPoint(x: 124, y: 74),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }
        // Delicate golden-brown veins
        ctx.setStrokeColor(CGColor(red: 0.52, green: 0.16, blue: 0.06, alpha: 0.62))
        ctx.setLineWidth(3.2)
        ctx.setLineCap(.round)
        for tip in [CGPoint(x: 124, y: 204), CGPoint(x: 62, y: 154), CGPoint(x: 186, y: 154), CGPoint(x: 56, y: 122), CGPoint(x: 192, y: 122)] {
            ctx.move(to: CGPoint(x: 124, y: 92))
            ctx.addLine(to: tip)
            ctx.strokePath()
        }
        ctx.restoreGState()

        ctx.addPath(leaf)
        ctx.setStrokeColor(CGColor(red: 0.42, green: 0.10, blue: 0.06, alpha: 0.92))
        ctx.setLineWidth(4.5)
        ctx.setLineJoin(.round)
        ctx.strokePath()

        return ctx.makeImage()
    }

    /// Renders a warm golden crescent moon accompanied by two tiny glowing fireflies for Fireflies mode.
    static func renderFirefliesMoonImage(size: Int = 256) -> CGImage? {
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        let scale = CGFloat(size) / 256.0
        ctx.scaleBy(x: scale, y: scale)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.interpolationQuality = .high

        // Exact circle-circle intersection crescent moon for razor-sharp, clean tips
        let c1 = CGPoint(x: 116, y: 132)
        let r1: CGFloat = 76
        let c2 = CGPoint(x: 152, y: 150)
        let r2: CGFloat = 64
        let dx = c2.x - c1.x
        let dy = c2.y - c1.y
        let d = hypot(dx, dy)
        let a = (r1 * r1 - r2 * r2 + d * d) / (2 * d)
        let h = sqrt(max(0, r1 * r1 - a * a))
        let mx = c1.x + a * dx / d
        let my = c1.y + a * dy / d
        let pTop = CGPoint(x: mx - h * dy / d, y: my + h * dx / d)
        let pBot = CGPoint(x: mx + h * dy / d, y: my - h * dx / d)

        let moon = CGMutablePath()
        moon.addArc(
            center: c1,
            radius: r1,
            startAngle: atan2(pTop.y - c1.y, pTop.x - c1.x),
            endAngle: atan2(pBot.y - c1.y, pBot.x - c1.x),
            clockwise: false
        )
        moon.addArc(
            center: c2,
            radius: r2,
            startAngle: atan2(pBot.y - c2.y, pBot.x - c2.x),
            endAngle: atan2(pTop.y - c2.y, pTop.x - c2.x),
            clockwise: true
        )
        moon.closeSubpath()

        ctx.saveGState()
        ctx.addPath(moon)
        ctx.clip()
        let moonColors = [
            CGColor(red: 1.0, green: 0.98, blue: 0.80, alpha: 1),
            CGColor(red: 1.0, green: 0.86, blue: 0.34, alpha: 1),
            CGColor(red: 0.88, green: 0.58, blue: 0.14, alpha: 1)
        ] as CFArray
        if let grad = CGGradient(colorsSpace: cs, colors: moonColors, locations: [0.0, 0.54, 1.0]) {
            ctx.drawLinearGradient(
                grad,
                start: CGPoint(x: 56, y: 204),
                end: CGPoint(x: 162, y: 66),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }
        ctx.restoreGState()

        ctx.addPath(moon)
        ctx.setStrokeColor(CGColor(red: 0.56, green: 0.34, blue: 0.06, alpha: 0.88))
        ctx.setLineWidth(4.5)
        ctx.setLineJoin(.round)
        ctx.strokePath()

        // Two tiny luminous firefly dots nestled inside the crescent curve
        let fireflies: [(CGPoint, CGFloat, CGColor)] = [
            (CGPoint(x: 156, y: 154), 11, CGColor(red: 0.68, green: 0.96, blue: 0.62, alpha: 1)),
            (CGPoint(x: 186, y: 120), 8, CGColor(red: 1.0, green: 0.92, blue: 0.48, alpha: 1))
        ]
        for (pt, r, col) in fireflies {
            let glowColors = [col, CGColor(red: 1, green: 1, blue: 0.7, alpha: 0)] as CFArray
            if let glow = CGGradient(colorsSpace: cs, colors: glowColors, locations: [0, 1]) {
                ctx.drawRadialGradient(
                    glow,
                    startCenter: pt,
                    startRadius: 0,
                    endCenter: pt,
                    endRadius: r * 2.4,
                    options: [.drawsBeforeStartLocation]
                )
            }
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 0.94, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: pt.x - r * 0.55, y: pt.y - r * 0.55, width: r * 1.1, height: r * 1.1))
        }

        return ctx.makeImage()
    }
}
