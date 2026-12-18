import simd

/// Data the snowball shader needs. Layout must match `SnowballUniforms` in SnowShaders.metal.
struct SnowballUniforms {
    var viewportSize: SIMD2<Float>
    var center: SIMD2<Float>
    var velocity: SIMD2<Float>
    var radius: Float
    var rollAngle: Float
    var visibility: Float
    var squash: Float
    var contrastSoftness: Float
}

/// A small snowball that runs after the mouse pointer on a damped spring.
///
/// All values are in drawable pixels (top-left origin), matching `WeatherUniforms`.
/// The snowball trails slightly below and to the right of the pointer so it never covers
/// the click point, rolls in the direction it travels, and fades out when the pointer
/// leaves this display.
struct CursorSnowballState {
    /// Snowball radius in points.
    static let radiusPoints: Float = 9
    /// Where the snowball settles relative to the pointer tip, in points.
    static let restOffsetPoints = SIMD2<Float>(20, 24)
    /// Fastest the snowball can run, in points per second.
    static let maxSpeedPoints: Float = 2400
    /// Spring stiffness (1/s²). Higher means it catches up faster.
    static let stiffness: Float = 70

    private(set) var position: SIMD2<Float> = .zero
    private(set) var velocity: SIMD2<Float> = .zero
    /// Accumulated rotation in radians, positive when rolling right.
    private(set) var rollAngle: Float = 0
    /// 0 = hidden, 1 = fully shown.
    private(set) var visibility: Float = 0

    var isVisible: Bool { visibility > 0.003 }

    /// Advances the simulation.
    /// - Parameters:
    ///   - cursor: Pointer position on this display in pixels, or nil when the pointer is elsewhere.
    ///   - deltaTime: Frame time in seconds.
    ///   - scale: Backing scale factor (points → pixels).
    ///   - motionScale: Below 1 when Reduce Motion or comfort mode asks for calmer motion; removes the bouncy overshoot.
    mutating func step(cursor: SIMD2<Float>?, deltaTime: Float, scale: Float, motionScale: Float = 1) {
        let dt = min(max(deltaTime, 0), 1.0 / 20.0)
        guard dt > 0 else { return }
        let s = max(scale, 1)

        guard let cursor else {
            // Pointer left this display: let the ball coast to a stop while it fades out.
            velocity *= exp(-6 * dt)
            position += velocity * dt
            rollAngle += velocity.x * dt / (Self.radiusPoints * s)
            visibility = max(0, visibility - dt * 4)
            return
        }

        let target = cursor + Self.restOffsetPoints * s
        if !isVisible {
            // Appear next to the pointer instead of flying in from where it was last seen.
            position = target
            velocity = .zero
        }
        visibility = min(1, visibility + dt * 5)

        // Slightly under-damped spring gives a playful little overshoot; calm motion removes it.
        let dampingRatio: Float = motionScale < 0.99 ? 1.0 : 0.6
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

        rollAngle += velocity.x * dt / (Self.radiusPoints * s)
        // Keep the angle small so Float precision never degrades the spinning texture.
        rollAngle = rollAngle.truncatingRemainder(dividingBy: 2 * .pi)
    }

    mutating func reset() {
        velocity = .zero
        visibility = 0
    }

    /// 0 at rest, up to 1 at full speed: the shader stretches the ball along its motion.
    func squash(scale: Float) -> Float {
        let speed = simd_length(velocity) / (Self.maxSpeedPoints * max(scale, 1))
        return min(1, speed * 1.6)
    }

    func uniforms(viewportSize: SIMD2<Float>, scale: Float, contrastSoftness: Float) -> SnowballUniforms {
        SnowballUniforms(
            viewportSize: viewportSize,
            center: position,
            velocity: velocity,
            radius: Self.radiusPoints * max(scale, 1),
            rollAngle: rollAngle,
            visibility: visibility,
            squash: squash(scale: scale),
            contrastSoftness: contrastSoftness
        )
    }
}
