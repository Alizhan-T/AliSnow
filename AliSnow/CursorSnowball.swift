import simd

/// Data the snowball shader needs. Layout must match `SnowballUniforms` in SnowShaders.metal.
struct SnowballUniforms {
    /// Columns of the view → snowball body rotation (inverse of the ball's orientation), w unused.
    var bodyFromView0: SIMD4<Float>
    var bodyFromView1: SIMD4<Float>
    var bodyFromView2: SIMD4<Float>
    var viewportSize: SIMD2<Float>
    var center: SIMD2<Float>
    var velocity: SIMD2<Float>
    var radius: Float
    var visibility: Float
    var squash: Float
    var contrastSoftness: Float
    var time: Float
    var seed: Float
}

/// A snowball that runs after the mouse pointer on a damped spring.
///
/// All values are in drawable pixels (top-left origin), matching `WeatherUniforms`.
/// The snowball trails slightly below and to the right of the pointer so it never covers
/// the click point, rolls in 3D in the direction it travels, sheds snow crumbs when it runs
/// fast, and fades out when the pointer leaves this display.
struct CursorSnowballState {
    /// Snowball radius in points.
    static let radiusPoints: Float = 12
    /// Where the snowball settles relative to the pointer tip, in points.
    static let restOffsetPoints = SIMD2<Float>(24, 28)
    /// Fastest the snowball can run, in points per second.
    static let maxSpeedPoints: Float = 2400
    /// Spring stiffness (1/s²). Higher means it catches up faster.
    static let stiffness: Float = 70
    /// Below this speed (points per second) the ball sheds no crumbs.
    static let crumbSpeedThresholdPoints: Float = 260
    /// Crumbs per second at full speed.
    static let maxCrumbsPerSecond: Float = 70

    private(set) var position: SIMD2<Float> = .zero
    private(set) var velocity: SIMD2<Float> = .zero
    /// Ball orientation: maps body-space points to view space (x right, y down, z toward the viewer).
    private(set) var orientation = simd_quatf(angle: 0, axis: SIMD3<Float>(0, 0, 1))
    /// 0 = hidden, 1 = fully shown.
    private(set) var visibility: Float = 0
    private var crumbAccumulator: Float = 0
    /// Random per-ball texture seed so every display gets its own snowball.
    let seed = Float.random(in: 0...97)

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
            roll(deltaTime: dt, scale: s)
            visibility = max(0, visibility - dt * 4)
            return
        }

        let target = cursor + Self.restOffsetPoints * s
        if !isVisible {
            // Appear next to the pointer instead of flying in from where it was last seen.
            position = target
            velocity = .zero
            crumbAccumulator = 0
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

        roll(deltaTime: dt, scale: s)
    }

    /// Rolls the ball like it travels over the screen: the axis lies in the screen plane,
    /// perpendicular to the motion, and the angle equals distance / radius.
    private mutating func roll(deltaTime dt: Float, scale s: Float) {
        let speed = simd_length(velocity)
        guard speed > 0.001 else { return }
        let axis = SIMD3<Float>(-velocity.y, velocity.x, 0) / speed
        let angle = speed * dt / (Self.radiusPoints * s)
        orientation = simd_normalize(simd_quatf(angle: angle, axis: axis) * orientation)
    }

    mutating func reset() {
        velocity = .zero
        visibility = 0
        crumbAccumulator = 0
    }

    /// 0 at rest, up to 1 at full speed: the shader stretches the ball along its motion.
    func squash(scale: Float) -> Float {
        let speed = simd_length(velocity) / (Self.maxSpeedPoints * max(scale, 1))
        return min(1, speed * 1.6)
    }

    /// How many snow crumbs the ball sheds this frame. Fractions carry over between frames,
    /// so the crumb rate does not depend on the frame rate.
    mutating func crumbsToShed(deltaTime: Float, scale: Float, motionScale: Float = 1) -> Int {
        guard isVisible, motionScale >= 0.99 else {
            crumbAccumulator = 0
            return 0
        }
        let s = max(scale, 1)
        let speed = simd_length(velocity) / s
        let threshold = Self.crumbSpeedThresholdPoints
        guard speed > threshold else {
            crumbAccumulator = 0
            return 0
        }
        let t = min(1, (speed - threshold) / (Self.maxSpeedPoints * 0.5 - threshold))
        crumbAccumulator += Self.maxCrumbsPerSecond * t * min(max(deltaTime, 0), 1.0 / 20.0)
        let count = Int(crumbAccumulator)
        crumbAccumulator -= Float(count)
        return min(count, 6)
    }

    /// A point on the back-bottom of the ball where crumbs break off, in pixels.
    func crumbOrigin(scale: Float) -> SIMD2<Float> {
        let s = max(scale, 1)
        let radius = Self.radiusPoints * s
        let speed = simd_length(velocity)
        let back = speed > 0.001 ? -velocity / speed : SIMD2<Float>(0, 0)
        return position + back * radius * 0.7 + SIMD2<Float>(0, radius * 0.55)
    }

    func uniforms(viewportSize: SIMD2<Float>, scale: Float, contrastSoftness: Float, time: Float) -> SnowballUniforms {
        let bodyFromView = simd_matrix3x3(orientation.inverse)
        return SnowballUniforms(
            bodyFromView0: SIMD4<Float>(bodyFromView.columns.0, 0),
            bodyFromView1: SIMD4<Float>(bodyFromView.columns.1, 0),
            bodyFromView2: SIMD4<Float>(bodyFromView.columns.2, 0),
            viewportSize: viewportSize,
            center: position,
            velocity: velocity,
            radius: Self.radiusPoints * max(scale, 1),
            visibility: visibility,
            squash: squash(scale: scale),
            contrastSoftness: contrastSoftness,
            time: time,
            seed: seed
        )
    }
}
