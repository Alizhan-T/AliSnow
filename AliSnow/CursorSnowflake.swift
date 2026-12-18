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
    static let radiusPoints: Float = 20
    /// Where the flake settles relative to the pointer tip, in points.
    static let restOffsetPoints = SIMD2<Float>(30, 34)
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
