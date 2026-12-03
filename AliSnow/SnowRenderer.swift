import AppKit
import Metal
import MetalKit
import simd

struct WeatherParticle {
    var position: SIMD2<Float>
    var velocity: SIMD2<Float>
    var size: Float
    var depth: Float
    var phase: Float
    var alpha: Float
    var rotation: Float
    var spinSpeed: Float
    var colorVariant: Float
    var splashTimer: Float
}

struct SnowDebris {
    var position: SIMD2<Float>
    var velocity: SIMD2<Float>
    var size: Float
    var life: Float
    var maxLife: Float
    var colorVariant: Float
    var rotation: Float
    var spinSpeed: Float
    var canRedeposit: Float
    var pad: Float
}

struct WeatherUniforms {
    var viewportSize: SIMD2<Float>
    var mousePosition: SIMD2<Float>
    var prevMousePosition: SIMD2<Float>
    var mouseVelocity: SIMD2<Float>
    var deltaTime: Float
    var time: Float
    var windStrength: Float
    var cursorRadius: Float
    var cursorEnabled: Float
    var backingScale: Float
    var lightningFlash: Float
    var accumulationEnabled: Float
    var eyeComfort: Float
    var readingFocusStrength: Float
    var motionScale: Float
    var contrastSoftness: Float
    var santaActive: Float
    var santaCenterX: Float
    var santaDirection: Float
    var windowTopsEnabled: UInt32
    var debrisCount: UInt32
    var particleCount: UInt32
    var weatherMode: UInt32
    var obstacleCount: UInt32
    var heightmapBins: UInt32
}

enum ShaderLoadSource: String, Sendable {
    case defaultMetallib = "default.metallib"
    case runtimeSourceFallback = "SnowShaders.metal (runtime fallback)"
}

enum RendererInitError: LocalizedError, Sendable {
    case noMetalDevice
    case commandQueueFailed
    case shaderSourceMissing
    case shaderCompileFailed(String)
    case missingShaderFunction(String)
    case pipelineFailed(String)
    case bufferAllocationFailed

    var errorDescription: String? {
        switch self {
        case .noMetalDevice:
            return "No compatible Metal GPU was found on this Mac."
        case .commandQueueFailed:
            return "Failed to create a Metal command queue."
        case .shaderSourceMissing:
            return "Precompiled default.metallib is missing and SnowShaders.metal was not found in the app bundle."
        case .shaderCompileFailed(let detail):
            return "Failed to compile Metal shaders: \(detail)"
        case .missingShaderFunction(let name):
            return "Required Metal shader function '\(name)' is missing from the shader library."
        case .pipelineFailed(let detail):
            return "Failed to create Metal render/compute pipeline: \(detail)"
        case .bufferAllocationFailed:
            return "Failed to allocate GPU particle buffers."
        }
    }
}

@MainActor
final class SnowRenderer: NSObject, MTKViewDelegate {
    private static let heightmapBinCount = 256
    private static let maxObstacles = DesktopObstacleScanner.maxObstacles
    private static let maxDebrisCount = 1536
    /// Cache compiled shader library per GPU device so multi-display setups never recompile source redundantly.
    private static var cachedLibraryByDeviceID: [UInt64: (library: MTLLibrary, source: ShaderLoadSource)] = [:]
    private static var cachedSantaTextureByDeviceID: [UInt64: MTLTexture] = [:]

    let shaderLoadSource: ShaderLoadSource

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let updatePipeline: MTLComputePipelineState
    private let smoothPipeline: MTLComputePipelineState
    private let updateDebrisPipeline: MTLComputePipelineState
    private let particlePipeline: MTLRenderPipelineState
    private let bottomDriftPipeline: MTLRenderPipelineState
    private let obstacleCapPipeline: MTLRenderPipelineState
    private let atmospherePipeline: MTLRenderPipelineState
    private let debrisPipeline: MTLRenderPipelineState
    private let santaPipeline: MTLRenderPipelineState
    private let santaTexture: MTLTexture?

    private let particleBuffer: MTLBuffer
    private let debrisBuffer: MTLBuffer
    private let obstacleBuffer: MTLBuffer
    private let bottomHeightmapBuffer: MTLBuffer
    private let smoothedBottomBuffer: MTLBuffer
    private let obstacleCapsBuffer: MTLBuffer
    private let smoothedCapsBuffer: MTLBuffer

    private weak var mtkView: MTKView?
    private let maxParticleCount: Int
    private var activeParticleCount: Int
    private var debrisWriteIndex: Int = 0
    private var debrisActiveUntil: Float = 0
    private var cachedPeakDrift: Float = 0
    private var lastPeakDriftCheckTime: Float = -10
    private var cachedBoundsSize: CGSize = .zero
    private var cachedBackingScale: CGFloat = 0
    private var viewportSize: SIMD2<Float> = .zero
    private var lastFrameTime: CFTimeInterval = CACurrentMediaTime()
    private var elapsedTime: Float = 0
    private var lastMousePosition: SIMD2<Float>?
    private var smoothedMouseVelocity: SIMD2<Float> = .zero

    private var obstacleInterpolator = ObstacleInterpolator(maxCount: SnowRenderer.maxObstacles)
    private var activeSlotIDs: [UInt64] = []
    private var scratchPrevIDs: [UInt64] = []
    private var scratchPrevRects: [ObstacleRect] = []
    private var scratchPrevRawCaps: [UInt32] = []
    private var scratchPrevSmoothCaps: [Float] = []
    private var obstacleCount: Int = 0
    private var santaState = SantaPlowState()
    private var lightningFlash: Float = 0
    private var lightningAge: Float = -1
    private var lightningPeak: Float = 0
    private var lightningDuration: Float = 0.85
    private var nextLightningTime: Float = 9.0
    // Simulation buffers are shared and persist between frames. The CPU may touch them
    // only once the last GPU submission has finished using them.
    private var lastSubmission: MTLCommandBuffer?
    private var needsClearFrameBeforePause = false
    var onDidPauseAfterClear: (() -> Void)?

    var weatherMode: WeatherMode = .snow {
        didSet {
            if weatherMode != oldValue {
                clearAccumulation()
                resetSplashTimers()
            }
        }
    }

    var isSnowing: Bool = true {
        didSet {
            guard isSnowing != oldValue else { return }
            lastMousePosition = nil
            smoothedMouseVelocity = .zero
            if isSnowing {
                lastFrameTime = CACurrentMediaTime()
                needsClearFrameBeforePause = false
                mtkView?.isPaused = false
            } else if mtkView?.window?.isVisible == false {
                needsClearFrameBeforePause = false
                mtkView?.isPaused = true
            } else {
                // Draw one clean transparent frame, then pause MTKView (0% CPU/GPU)
                needsClearFrameBeforePause = true
                mtkView?.isPaused = false
            }
        }
    }

    var cursorInteractionEnabled: Bool = true {
        didSet {
            if !cursorInteractionEnabled {
                lastMousePosition = nil
                smoothedMouseVelocity = .zero
            }
        }
    }
    var accumulationEnabled: Bool = true {
        didSet {
            if !accumulationEnabled && oldValue {
                clearAccumulation(animated: false)
            }
        }
    }
    var windowTopsEnabled = true
    var windStrength: Float = 0.25
    var cursorRadiusPoints: Float = 135.0
    var eyeComfort: Float = 0.35
    var readingFocusStrength: Float = 1.0
    var motionScale: Float = 1.0
    var contrastSoftness: Float = 0.0
    var allowLightning: Bool = true
    var autoSantaEnabled: Bool = true
    var intensityMultiplier: Double = 1.0 {
        didSet { recalculateActiveParticles() }
    }
    var intensity: Double = 0.60 {
        didSet { recalculateActiveParticles() }
    }

    nonisolated static func resolvedParticleCount(
        maxCount: Int,
        mode: WeatherMode,
        intensity: Double,
        intensityMultiplier: Double
    ) -> Int {
        let clamped = max(0.08, min(1.0, intensity * intensityMultiplier))
        let modeScale: Double
        switch mode {
        case .fireflies:
            modeScale = 0.14
        case .rain:
            modeScale = 0.64
        case .storm:
            modeScale = 0.88
        case .snow, .blizzard, .sakura, .autumn:
            modeScale = 1.0
        }
        return max(40, Int(Double(maxCount) * clamped * modeScale))
    }

    /// Smooth single-pulse atmospheric storm lightning envelope (soft rise + gentle fade, zero strobing).
    nonisolated static func stormLightningEnvelope(
        age: Float,
        peak: Float,
        duration: Float,
        eyeComfort: Float
    ) -> Float {
        guard age >= 0, duration > 0, age < duration, peak > 0 else { return 0 }
        let u = min(max(age / duration, 0), 1)
        let riseEnd: Float = 0.24
        let pulse: Float
        if u <= riseEnd {
            let t = u / riseEnd
            pulse = t * t * (3.0 - 2.0 * t)
        } else {
            let t = (u - riseEnd) / (1.0 - riseEnd)
            let s = 1.0 - (t * t * (3.0 - 2.0 * t))
            pulse = pow(max(s, 0), 1.25)
        }
        let comfortScale = 1.0 - min(max(eyeComfort, 0), 1) * 0.55
        return min(max(pulse * peak * comfortScale, 0), 1)
    }

    private func recalculateActiveParticles() {
        activeParticleCount = Self.resolvedParticleCount(
            maxCount: maxParticleCount,
            mode: weatherMode,
            intensity: intensity,
            intensityMultiplier: intensityMultiplier
        )
    }

    var activeParticlesReadout: Int { activeParticleCount }
    var trackedObstaclesReadout: Int { obstacleCount }

    private static func loadShaderLibrary(device: MTLDevice) throws -> (library: MTLLibrary, source: ShaderLoadSource) {
        if let cached = cachedLibraryByDeviceID[device.registryID] {
            return cached
        }

        // Prefer precompiled default.metallib whenever present in the bundle
        if let defaultLibrary = device.makeDefaultLibrary(),
           defaultLibrary.makeFunction(name: "updateWeather") != nil {
            let result = (defaultLibrary, ShaderLoadSource.defaultMetallib)
            cachedLibraryByDeviceID[device.registryID] = result
            return result
        }

        // Fallback to runtime compilation of bundled SnowShaders.metal only when default.metallib is unavailable
        guard let url = Bundle.main.url(forResource: "SnowShaders", withExtension: "metal") else {
            throw RendererInitError.shaderSourceMissing
        }
        do {
            let source = try String(contentsOf: url, encoding: .utf8)
            let compiled = try device.makeLibrary(source: source, options: nil)
            let result = (compiled, ShaderLoadSource.runtimeSourceFallback)
            cachedLibraryByDeviceID[device.registryID] = result
            return result
        } catch {
            throw RendererInitError.shaderCompileFailed(error.localizedDescription)
        }
    }

    private static func requireFunction(_ name: String, from library: MTLLibrary) throws -> MTLFunction {
        guard let fn = library.makeFunction(name: name) else {
            throw RendererInitError.missingShaderFunction(name)
        }
        return fn
    }

    private static func makeAlphaBlendedPipeline(
        device: MTLDevice,
        vertex: MTLFunction,
        fragment: MTLFunction,
        pixelFormat: MTLPixelFormat
    ) throws -> MTLRenderPipelineState {
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = pixelFormat
        descriptor.colorAttachments[0].isBlendingEnabled = true
        descriptor.colorAttachments[0].rgbBlendOperation = .add
        descriptor.colorAttachments[0].alphaBlendOperation = .add
        descriptor.colorAttachments[0].sourceRGBBlendFactor = .one
        descriptor.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        descriptor.colorAttachments[0].sourceAlphaBlendFactor = .one
        descriptor.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        return try device.makeRenderPipelineState(descriptor: descriptor)
    }

    init(mtkView: MTKView, maxParticleCount: Int = 2500) throws {
        guard let device = mtkView.device ?? MTLCreateSystemDefaultDevice() else {
            throw RendererInitError.noMetalDevice
        }
        guard let commandQueue = device.makeCommandQueue() else {
            throw RendererInitError.commandQueueFailed
        }

        let (library, loadSource) = try Self.loadShaderLibrary(device: device)
        let updateFn = try Self.requireFunction("updateWeather", from: library)
        let smoothFn = try Self.requireFunction("smoothAccumulation", from: library)
        let updateDebrisFn = try Self.requireFunction("updateDebris", from: library)
        let particleVert = try Self.requireFunction("particleVertex", from: library)
        let particleFrag = try Self.requireFunction("particleFragment", from: library)
        let driftVert = try Self.requireFunction("bottomDriftVertex", from: library)
        let driftFrag = try Self.requireFunction("bottomDriftFragment", from: library)
        let capVert = try Self.requireFunction("obstacleCapVertex", from: library)
        let capFrag = try Self.requireFunction("obstacleCapFragment", from: library)
        let fullVert = try Self.requireFunction("fullscreenVertex", from: library)
        let atmoFrag = try Self.requireFunction("atmosphereFragment", from: library)
        let debrisVert = try Self.requireFunction("debrisVertex", from: library)
        let debrisFrag = try Self.requireFunction("debrisFragment", from: library)
        let santaVert = try Self.requireFunction("santaVertex", from: library)
        let santaFrag = try Self.requireFunction("santaFragment", from: library)

        self.shaderLoadSource = loadSource
        self.device = device
        self.commandQueue = commandQueue
        self.mtkView = mtkView
        self.maxParticleCount = maxParticleCount
        self.activeParticleCount = Int(Double(maxParticleCount) * 0.60)

        mtkView.device = device
        mtkView.colorPixelFormat = .bgra8Unorm_srgb
        mtkView.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        mtkView.framebufferOnly = true
        mtkView.autoResizeDrawable = false
        mtkView.wantsLayer = true
        mtkView.layer?.isOpaque = false
        (mtkView.layer as? CAMetalLayer)?.isOpaque = false
        let initialScale = mtkView.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        mtkView.layer?.contentsScale = initialScale
        (mtkView.layer as? CAMetalLayer)?.contentsScale = initialScale
        if mtkView.bounds.width > 1 && mtkView.bounds.height > 1 {
            mtkView.drawableSize = CGSize(
                width: round(mtkView.bounds.width * initialScale),
                height: round(mtkView.bounds.height * initialScale)
            )
        }

        do {
            self.updatePipeline = try device.makeComputePipelineState(function: updateFn)
            self.smoothPipeline = try device.makeComputePipelineState(function: smoothFn)
            self.updateDebrisPipeline = try device.makeComputePipelineState(function: updateDebrisFn)
            self.particlePipeline = try Self.makeAlphaBlendedPipeline(
                device: device, vertex: particleVert, fragment: particleFrag, pixelFormat: mtkView.colorPixelFormat
            )
            self.bottomDriftPipeline = try Self.makeAlphaBlendedPipeline(
                device: device, vertex: driftVert, fragment: driftFrag, pixelFormat: mtkView.colorPixelFormat
            )
            self.obstacleCapPipeline = try Self.makeAlphaBlendedPipeline(
                device: device, vertex: capVert, fragment: capFrag, pixelFormat: mtkView.colorPixelFormat
            )
            self.atmospherePipeline = try Self.makeAlphaBlendedPipeline(
                device: device, vertex: fullVert, fragment: atmoFrag, pixelFormat: mtkView.colorPixelFormat
            )
            self.debrisPipeline = try Self.makeAlphaBlendedPipeline(
                device: device, vertex: debrisVert, fragment: debrisFrag, pixelFormat: mtkView.colorPixelFormat
            )
            self.santaPipeline = try Self.makeAlphaBlendedPipeline(
                device: device, vertex: santaVert, fragment: santaFrag, pixelFormat: mtkView.colorPixelFormat
            )
        } catch {
            throw RendererInitError.pipelineFailed(error.localizedDescription)
        }

        if let cachedTex = Self.cachedSantaTextureByDeviceID[device.registryID] {
            self.santaTexture = cachedTex
        } else {
            let tex = SantaPlowSprite.makeTexture(device: device)
            if let tex {
                Self.cachedSantaTextureByDeviceID[device.registryID] = tex
            }
            self.santaTexture = tex
        }

        let initialSize = Self.resolveInitialViewportSize(for: mtkView)
        self.viewportSize = initialSize
        let scale = Float(mtkView.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)

        var initialParticles: [WeatherParticle] = []
        initialParticles.reserveCapacity(maxParticleCount)
        for _ in 0..<maxParticleCount {
            let depth = Float.random(in: 0.18...1.0)
            // Stored in logical points so apparent size stays identical across 1x and 2x Retina displays
            let pointSize = 1.6 + depth * 3.4
            let fallSpeed = (40.0 + depth * 90.0) * scale
            initialParticles.append(
                WeatherParticle(
                    position: SIMD2<Float>(
                        Float.random(in: 0...max(initialSize.x, 1)),
                        Float.random(in: 0...max(initialSize.y, 1))
                    ),
                    velocity: SIMD2<Float>(Float.random(in: -15...15) * scale, fallSpeed),
                    size: pointSize,
                    depth: depth,
                    phase: Float.random(in: 0...(Float.pi * 2.0)),
                    alpha: 0.35 + depth * 0.6,
                    rotation: Float.random(in: 0...(Float.pi * 2.0)),
                    spinSpeed: Float.random(in: -2.2...2.2),
                    colorVariant: Float.random(in: 0...1),
                    splashTimer: 0
                )
            )
        }

        guard let particleBuf = device.makeBuffer(
                bytes: initialParticles,
                length: MemoryLayout<WeatherParticle>.stride * maxParticleCount,
                options: .storageModeShared
              ),
              let debrisBuf = device.makeBuffer(
                length: MemoryLayout<SnowDebris>.stride * Self.maxDebrisCount,
                options: .storageModeShared
              ),
              let obstacleBuf = device.makeBuffer(
                length: MemoryLayout<ObstacleRect>.stride * Self.maxObstacles,
                options: .storageModeShared
              ),
              let bottomRawBuf = device.makeBuffer(
                length: MemoryLayout<UInt32>.stride * Self.heightmapBinCount,
                options: .storageModeShared
              ),
              let bottomSmoothBuf = device.makeBuffer(
                length: MemoryLayout<Float>.stride * Self.heightmapBinCount,
                options: .storageModeShared
              ),
              let capsRawBuf = device.makeBuffer(
                length: MemoryLayout<UInt32>.stride * Self.maxObstacles,
                options: .storageModeShared
              ),
              let capsSmoothBuf = device.makeBuffer(
                length: MemoryLayout<Float>.stride * Self.maxObstacles,
                options: .storageModeShared
              )
        else {
            throw RendererInitError.bufferAllocationFailed
        }

        memset(debrisBuf.contents(), 0, debrisBuf.length)

        self.particleBuffer = particleBuf
        self.debrisBuffer = debrisBuf
        self.obstacleBuffer = obstacleBuf
        self.bottomHeightmapBuffer = bottomRawBuf
        self.smoothedBottomBuffer = bottomSmoothBuf
        self.obstacleCapsBuffer = capsRawBuf
        self.smoothedCapsBuffer = capsSmoothBuf

        super.init()

        activeSlotIDs.reserveCapacity(Self.maxObstacles)
        scratchPrevIDs.reserveCapacity(Self.maxObstacles)
        scratchPrevRects.reserveCapacity(Self.maxObstacles)
        scratchPrevRawCaps.reserveCapacity(Self.maxObstacles)
        scratchPrevSmoothCaps.reserveCapacity(Self.maxObstacles)

        clearAccumulation()
        mtkView.preferredFramesPerSecond = 60
        mtkView.delegate = self
    }

    private static func resolveInitialViewportSize(for view: MTKView) -> SIMD2<Float> {
        let drawable = view.drawableSize
        if drawable.width > 1 && drawable.height > 1 {
            return SIMD2<Float>(Float(drawable.width), Float(drawable.height))
        }
        let screenFrame = NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let scale = NSScreen.main?.backingScaleFactor ?? 2.0
        return SIMD2<Float>(Float(screenFrame.width * scale), Float(screenFrame.height * scale))
    }

    nonisolated static func effectiveFPS(requested: Int, lowPowerMode: Bool, autoThrottleLowPower: Bool, displayMaxFPS: Int) -> Int {
        let throttled = (autoThrottleLowPower && lowPowerMode) ? min(requested, 30) : requested
        let screenCap = max(30, min(120, displayMaxFPS))
        return max(24, min(screenCap, throttled))
    }

    func updateTargetFPS(_ fps: Int, autoThrottleLowPower: Bool) {
        guard let view = mtkView else { return }
        let isLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let displayMax = view.window?.screen?.maximumFramesPerSecond ?? NSScreen.main?.maximumFramesPerSecond ?? 60
        let resolved = Self.effectiveFPS(
            requested: fps,
            lowPowerMode: isLowPower,
            autoThrottleLowPower: autoThrottleLowPower,
            displayMaxFPS: displayMax
        )
        if view.preferredFramesPerSecond != resolved {
            view.preferredFramesPerSecond = resolved
        }
    }

    func summonSanta() {
        let scale = Float(mtkView?.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
        santaState.summon(viewportWidth: viewportSize.x, scale: scale)
    }

    func updateObstacles(_ obstacles: [TrackedObstacle]) {
        let scale = Float(mtkView?.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
        let events = obstacleInterpolator.updateTargets(obstacles, rapidMoveThresholdPx: 32.0 * scale)

        guard isSnowing && accumulationEnabled && weatherMode.supportsAccumulation && weatherMode.accumulationStyle != .splash && !events.isEmpty else {
            return
        }

        finishSharedBufferWork()
        let rawCaps = obstacleCapsBuffer.contents().bindMemory(to: UInt32.self, capacity: Self.maxObstacles)
        let smoothCaps = smoothedCapsBuffer.contents().bindMemory(to: Float.self, capacity: Self.maxObstacles)

        for event in events {
            switch event {
            case .disappeared(let id, let bounds):
                guard let slotIdx = activeSlotIDs.firstIndex(of: id), slotIdx < obstacleCount else { continue }
                if !windowTopsEnabled && obstacleBuffer.contents().assumingMemoryBound(to: ObstacleRect.self)[slotIdx].kind < 0.5 { continue }
                let cap = max(smoothCaps[slotIdx], Float(rawCaps[slotIdx]) / 100_000.0)
                if cap > 0.035 {
                    spawnWindowAvalanche(
                        bounds: bounds,
                        fullness: cap,
                        velocityImpulse: SIMD2<Float>(0, 28.0 * scale),
                        scale: scale,
                        canRedeposit: true
                    )
                    rawCaps[slotIdx] = 0
                    smoothCaps[slotIdx] = 0
                }
            case .movedRapidly(let id, let bounds, let velocityHint):
                guard let slotIdx = activeSlotIDs.firstIndex(of: id), slotIdx < obstacleCount else { continue }
                if !windowTopsEnabled && obstacleBuffer.contents().assumingMemoryBound(to: ObstacleRect.self)[slotIdx].kind < 0.5 { continue }
                let cap = max(smoothCaps[slotIdx], Float(rawCaps[slotIdx]) / 100_000.0)
                if cap > 0.08 {
                    let shakeRatio: Float = 0.40
                    let clampedImpulseX = max(-240.0 * scale, min(240.0 * scale, velocityHint.x * 2.5))
                    spawnWindowAvalanche(
                        bounds: bounds,
                        fullness: cap * shakeRatio,
                        velocityImpulse: SIMD2<Float>(clampedImpulseX, 15.0 * scale),
                        scale: scale,
                        canRedeposit: true
                    )
                    let remaining = cap * (1.0 - shakeRatio)
                    rawCaps[slotIdx] = UInt32(remaining * 100_000.0)
                    smoothCaps[slotIdx] = remaining
                }
            }
        }
    }

    private func spawnDebris(
        position: SIMD2<Float>,
        velocity: SIMD2<Float>,
        sizePoints: Float,
        life: Float,
        canRedeposit: Bool
    ) {
        let ptr = debrisBuffer.contents().bindMemory(to: SnowDebris.self, capacity: Self.maxDebrisCount)
        let idx = debrisWriteIndex % Self.maxDebrisCount
        debrisWriteIndex = (debrisWriteIndex + 1) % Self.maxDebrisCount
        debrisActiveUntil = max(debrisActiveUntil, elapsedTime + life + 0.15)

        ptr[idx] = SnowDebris(
            position: position,
            velocity: velocity,
            size: sizePoints,
            life: life,
            maxLife: life,
            colorVariant: Float.random(in: 0...1),
            rotation: Float.random(in: 0...(Float.pi * 2.0)),
            spinSpeed: Float.random(in: -5.5...5.5),
            canRedeposit: canRedeposit ? 1.0 : 0.0,
            pad: 0
        )
    }

    /// Breaks a window's accumulated snow cap into tumbling physical clumps & powder puffs that fall under gravity.
    private func spawnWindowAvalanche(
        bounds: SIMD4<Float>,
        fullness: Float,
        velocityImpulse: SIMD2<Float>,
        scale: Float,
        canRedeposit: Bool
    ) {
        let widthPoints = bounds.z / max(scale, 1.0)
        let baseCount = Int((widthPoints / 9.5) * max(0.25, min(1.0, fullness)))
        let count = max(18, min(145, baseCount))
        let capMaxH = 14.0 * scale * min(1.0, fullness)

        for _ in 0..<count {
            let t = Float.random(in: 0.03...0.97)
            let arch = sin(t * Float.pi)
            let x = bounds.x + t * bounds.z
            let y = bounds.y - Float.random(in: 0...(max(capMaxH * arch, 2.0 * scale)))

            // Mix of heavier chunky snow clods and lighter powder puffs
            let isClump = Float.random(in: 0...1) < 0.45
            let sizePt = isClump ? Float.random(in: 3.0...5.8) : Float.random(in: 1.5...3.0)
            let vx = velocityImpulse.x + Float.random(in: -85...85) * scale + (t - 0.5) * 70.0 * scale
            let vy = velocityImpulse.y + Float.random(in: -55...65) * scale
            let life = Float.random(in: 1.4...2.8)

            spawnDebris(
                position: SIMD2<Float>(x, y),
                velocity: SIMD2<Float>(vx, vy),
                sizePoints: sizePt,
                life: life,
                canRedeposit: canRedeposit
            )
        }
    }

    /// Spawns directional powder spray & snow clumps along the continuous cursor swipe segment [prevMouse, mousePos].
    private func spawnCursorSweepDebris(prevMouse: SIMD2<Float>, mousePos: SIMD2<Float>, mouseVel: SIMD2<Float>, scale: Float) {
        guard cursorInteractionEnabled && accumulationEnabled && weatherMode.supportsAccumulation && weatherMode.accumulationStyle != .splash else { return }
        let stepDist = simd_length(mousePos - prevMouse)
        let speed = simd_length(mouseVel)
        guard stepDist > 2.0 * scale || speed > 40.0 * scale else { return }

        let speedNorm = min(max(speed / (650.0 * scale), stepDist / (30.0 * scale)), 1.0)
        let samples = max(1, min(6, Int(ceil(stepDist / (24.0 * scale)))))

        // 1. Sample along cursor swipe segment through bottom snowdrift
        if min(prevMouse.y, mousePos.y) > viewportSize.y - 160.0 * scale || max(prevMouse.y, mousePos.y) > viewportSize.y - 160.0 * scale {
            if viewportSize.x > 1 {
                let smoothPtr = smoothedBottomBuffer.contents().bindMemory(to: Float.self, capacity: Self.heightmapBinCount)
                let maxDriftPx: Float = (weatherMode == .snow || weatherMode == .blizzard) ? 54.0 * scale : 24.0 * scale
                for stepIdx in 0..<samples {
                    let frac = Float(stepIdx + 1) / Float(samples)
                    let pt = simd_mix(prevMouse, mousePos, SIMD2<Float>(repeating: frac))
                    let normX = max(0, min(0.9999, pt.x / viewportSize.x))
                    let bin = min(Int(normX * Float(Self.heightmapBinCount)), Self.heightmapBinCount - 1)
                    let driftH = smoothPtr[bin]
                    if driftH > 0.02 {
                        let surfaceY = viewportSize.y - driftH * maxDriftPx
                        let spawnCount = max(2, Int(Float(3 + Int(speedNorm * 6)) * min(1.0, driftH * 2.5)))
                        for _ in 0..<spawnCount {
                            let x = pt.x + Float.random(in: -22...22) * scale
                            let y = min(viewportSize.y - 2.0 * scale, surfaceY + Float.random(in: -8...12) * scale)
                            let vx = mouseVel.x * Float.random(in: 0.35...0.75) + Float.random(in: -140...140) * scale
                            let vy = -Float.random(in: 140...360) * scale * (0.55 + 0.65 * speedNorm)
                            spawnDebris(
                                position: SIMD2<Float>(x, y),
                                velocity: SIMD2<Float>(vx, vy),
                                sizePoints: Float.random(in: 2.0...5.2),
                                life: Float.random(in: 0.6...1.35),
                                canRedeposit: false
                            )
                        }
                    }
                }
            }
        }

        // 2. Check window / Finder folder snow caps swept by the cursor segment
        if obstacleCount > 0 {
            let obsPtr = obstacleBuffer.contents().bindMemory(to: ObstacleRect.self, capacity: Self.maxObstacles)
            let smoothCaps = smoothedCapsBuffer.contents().bindMemory(to: Float.self, capacity: Self.maxObstacles)
            let hitRadius = cursorRadiusPoints * 0.62 * scale
            for i in 0..<obstacleCount {
                if !windowTopsEnabled && obsPtr[i].kind < 0.5 { continue }
                let cap = smoothCaps[i]
                guard cap > 0.03 else { continue }
                let b = obsPtr[i].bounds
                let capCenter = SIMD2<Float>(b.x + b.z * 0.5, b.y)
                let ab = mousePos - prevMouse
                let abLenSq = simd_dot(ab, ab)
                let t = abLenSq > 0.0001 ? max(0, min(1, simd_dot(capCenter - prevMouse, ab) / abLenSq)) : 1.0
                let closest = prevMouse + ab * t
                let dx = max(abs(closest.x - capCenter.x) - b.z * 0.5, 0)
                let dy = abs(closest.y - b.y)
                if sqrt(dx * dx + dy * dy) < hitRadius {
                    let spawnCount = max(4, Int(5 + speedNorm * 12))
                    let clampedX = max(b.x, min(b.x + b.z, closest.x))
                    for _ in 0..<spawnCount {
                        let x = clampedX + Float.random(in: -32...32) * scale
                        let y = b.y - Float.random(in: 0...(12.0 * scale * cap))
                        let vx = mouseVel.x * Float.random(in: 0.35...0.75) + Float.random(in: -130...130) * scale
                        let vy = -Float.random(in: 95...260) * scale
                        spawnDebris(
                            position: SIMD2<Float>(x, y),
                            velocity: SIMD2<Float>(vx, vy),
                            sizePoints: Float.random(in: 2.0...4.8),
                            life: Float.random(in: 0.65...1.45),
                            canRedeposit: false
                        )
                    }
                }
            }
        }
    }

    /// Throws a lively snow fountain forward & upward off Santa's front plow blade as he cuts through snowdrifts.
    private func spawnSantaPlowSpray(bladeX: Float, direction: Float, scale: Float) {
        guard viewportSize.x > 1, bladeX >= -20.0 * scale, bladeX <= viewportSize.x + 20.0 * scale else { return }
        let normX = max(0, min(0.9999, bladeX / viewportSize.x))
        let bin = min(Int(normX * Float(Self.heightmapBinCount)), Self.heightmapBinCount - 1)
        let smoothPtr = smoothedBottomBuffer.contents().bindMemory(to: Float.self, capacity: Self.heightmapBinCount)

        // Sample peak snow depth right in front of the blade
        let b0 = max(0, bin - 2)
        let b1 = min(Self.heightmapBinCount - 1, bin + 2)
        var localDepth: Float = 0
        for i in b0...b1 {
            localDepth = max(localDepth, smoothPtr[i])
        }

        // Always kick up a subtle snow dusting off the blade, and a dramatic fountain when cutting deep drifts!
        let count = localDepth > 0.025 ? max(4, Int(5 + localDepth * 20.0)) : 1
        let maxDriftPx: Float = (weatherMode == .snow || weatherMode == .blizzard) ? 54.0 * scale : 24.0 * scale
        let baseY = viewportSize.y - max(4.0 * scale, localDepth * maxDriftPx * 0.55)

        for _ in 0..<count {
            let x = bladeX + Float.random(in: -8...10) * scale * direction
            let y = baseY - Float.random(in: 0...(18.0 * scale))
            let forwardSpeed = Float.random(in: 120...340) * scale * (0.65 + localDepth * 0.75)
            let liftSpeed = -Float.random(in: 160...420) * scale * (0.60 + localDepth * 0.85)
            let sizePt = localDepth > 0.05 ? Float.random(in: 2.0...5.6) : Float.random(in: 1.4...2.6)
            spawnDebris(
                position: SIMD2<Float>(x, y),
                velocity: SIMD2<Float>(direction * forwardSpeed, liftSpeed),
                sizePoints: sizePt,
                life: Float.random(in: 0.65...1.45),
                canRedeposit: false
            )
        }
    }

    private func peakBottomDrift() -> Float {
        let ptr = smoothedBottomBuffer.contents().bindMemory(to: Float.self, capacity: Self.heightmapBinCount)
        var peak: Float = 0
        for i in 0..<Self.heightmapBinCount {
            if ptr[i] > peak { peak = ptr[i] }
        }
        return peak
    }

    private func stepAndUploadObstacles(deltaTime dt: Float) {
        // Fast path: when obstacles haven't moved or faded, skip all allocations and GPU buffer rewrites!
        if obstacleInterpolator.isSettled {
            return
        }

        obstacleInterpolator.stepInPlace(deltaTime: dt)
        let entries = obstacleInterpolator.entries
        let count = min(entries.count, Self.maxObstacles)
        let dst = obstacleBuffer.contents().bindMemory(to: ObstacleRect.self, capacity: Self.maxObstacles)
        let rawCaps = obstacleCapsBuffer.contents().bindMemory(to: UInt32.self, capacity: Self.maxObstacles)
        let smoothCaps = smoothedCapsBuffer.contents().bindMemory(to: Float.self, capacity: Self.maxObstacles)

        // Preserve existing snow cap height matched cleanly by stable obstacle ID first, then proximity fallback,
        // reusing pre-allocated scratch buffers so draw() makes zero heap allocations.
        scratchPrevIDs.removeAll(keepingCapacity: true)
        scratchPrevIDs.append(contentsOf: activeSlotIDs)
        scratchPrevRects.removeAll(keepingCapacity: true)
        scratchPrevRawCaps.removeAll(keepingCapacity: true)
        scratchPrevSmoothCaps.removeAll(keepingCapacity: true)
        for i in 0..<obstacleCount {
            scratchPrevRects.append(dst[i])
            scratchPrevRawCaps.append(rawCaps[i])
            scratchPrevSmoothCaps.append(smoothCaps[i])
        }

        activeSlotIDs.removeAll(keepingCapacity: true)
        for i in 0..<count {
            let entry = entries[i]
            let newRect = entry.current
            let newID = entry.id
            dst[i] = newRect
            activeSlotIDs.append(newID)
            var matchedRaw: UInt32 = 0
            var matchedSmooth: Float = 0

            if let prevIdx = scratchPrevIDs.firstIndex(of: newID), prevIdx < scratchPrevRawCaps.count {
                matchedRaw = scratchPrevRawCaps[prevIdx]
                matchedSmooth = scratchPrevSmoothCaps[prevIdx]
            } else {
                for j in 0..<scratchPrevRects.count {
                    let delta = simd_abs(scratchPrevRects[j].bounds - newRect.bounds)
                    if delta.x < 24 && delta.y < 24 && delta.z < 28 {
                        matchedRaw = scratchPrevRawCaps[j]
                        matchedSmooth = scratchPrevSmoothCaps[j]
                        break
                    }
                }
            }
            rawCaps[i] = matchedRaw
            smoothCaps[i] = matchedSmooth
        }

        if count < Self.maxObstacles {
            for i in count..<Self.maxObstacles {
                rawCaps[i] = 0
                smoothCaps[i] = 0
            }
        }
        obstacleCount = count
    }

    func clearAccumulation(animated: Bool = false) {
        finishSharedBufferWork()
        if animated && isSnowing && viewportSize.x > 1 && weatherMode.supportsAccumulation && weatherMode.accumulationStyle != .splash {
            let scale = Float(mtkView?.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
            let smoothBottom = smoothedBottomBuffer.contents().bindMemory(to: Float.self, capacity: Self.heightmapBinCount)
            for bin in stride(from: 0, to: Self.heightmapBinCount, by: 4) {
                let h = smoothBottom[bin]
                guard h > 0.03 else { continue }
                let x = (Float(bin) + 0.5) / Float(Self.heightmapBinCount) * viewportSize.x
                let y = viewportSize.y - h * 40.0 * scale
                for _ in 0..<3 {
                    spawnDebris(
                        position: SIMD2<Float>(x + Float.random(in: -12...12) * scale, y),
                        velocity: SIMD2<Float>(Float.random(in: 120...340) * scale, -Float.random(in: 140...320) * scale),
                        sizePoints: Float.random(in: 2.0...4.8),
                        life: Float.random(in: 0.7...1.4),
                        canRedeposit: false
                    )
                }
            }
            let obsPtr = obstacleBuffer.contents().bindMemory(to: ObstacleRect.self, capacity: Self.maxObstacles)
            let smoothCaps = smoothedCapsBuffer.contents().bindMemory(to: Float.self, capacity: Self.maxObstacles)
            for i in 0..<obstacleCount where smoothCaps[i] > 0.04 {
                if !windowTopsEnabled && obsPtr[i].kind < 0.5 { continue }
                spawnWindowAvalanche(
                    bounds: obsPtr[i].bounds,
                    fullness: smoothCaps[i],
                    velocityImpulse: SIMD2<Float>(160.0 * scale, -120.0 * scale),
                    scale: scale,
                    canRedeposit: false
                )
            }
        }

        if !animated {
            memset(debrisBuffer.contents(), 0, debrisBuffer.length)
            debrisActiveUntil = 0
        }
        cachedPeakDrift = 0
        memset(bottomHeightmapBuffer.contents(), 0, bottomHeightmapBuffer.length)
        memset(smoothedBottomBuffer.contents(), 0, smoothedBottomBuffer.length)
        memset(obstacleCapsBuffer.contents(), 0, obstacleCapsBuffer.length)
        memset(smoothedCapsBuffer.contents(), 0, smoothedCapsBuffer.length)
    }

    private func resetSplashTimers() {
        finishSharedBufferWork()
        let ptr = particleBuffer.contents().bindMemory(to: WeatherParticle.self, capacity: maxParticleCount)
        for i in 0..<maxParticleCount {
            ptr[i].splashTimer = 0
        }
        lightningFlash = 0
        lightningAge = -1
        lightningPeak = 0
        nextLightningTime = elapsedTime + Float.random(in: 7.0...14.0)
        // Recalculate active particle count for mode (e.g. fireflies, rain, storm)
        recalculateActiveParticles()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        guard size.width > 1, size.height > 1 else { return }
        let newSize = SIMD2<Float>(Float(size.width), Float(size.height))
        let oldSize = viewportSize
        viewportSize = newSize

        if oldSize.x > 1 && oldSize.y > 1 {
            let scaleX = newSize.x / oldSize.x
            let scaleY = newSize.y / oldSize.y
            finishSharedBufferWork()
            let ptr = particleBuffer.contents().bindMemory(to: WeatherParticle.self, capacity: maxParticleCount)
            for i in 0..<maxParticleCount {
                ptr[i].position.x *= scaleX
                ptr[i].position.y *= scaleY
            }
        }
    }

    nonisolated static func nativePixelSize(boundsSize: CGSize, backingScale: CGFloat) -> CGSize {
        let safeScale = max(backingScale, 1.0)
        return CGSize(
            width: max(1, round(boundsSize.width * safeScale)),
            height: max(1, round(boundsSize.height * safeScale))
        )
    }

    func syncNativeDrawableSize(for screen: NSScreen? = nil) {
        guard let view = mtkView else { return }
        let targetScale = screen?.backingScaleFactor
            ?? view.window?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor
            ?? 2.0
        view.layer?.contentsScale = targetScale
        (view.layer as? CAMetalLayer)?.contentsScale = targetScale

        let boundsSize = view.bounds.size
        guard boundsSize.width > 1, boundsSize.height > 1 else { return }
        let backingSize = view.window != nil ? view.convertToBacking(boundsSize) : Self.nativePixelSize(boundsSize: boundsSize, backingScale: targetScale)
        let nativeSize = CGSize(width: max(1, round(backingSize.width)), height: max(1, round(backingSize.height)))
        if view.drawableSize != nativeSize {
            view.drawableSize = nativeSize
            mtkView(view, drawableSizeWillChange: nativeSize)
        }
    }

    private func finishSharedBufferWork() {
        lastSubmission?.waitUntilCompleted()
        lastSubmission = nil
    }

    func draw(in view: MTKView) {
        autoreleasepool {
            drawFrame(in: view)
        }
    }

    private func drawFrame(in view: MTKView) {
        // Skip a busy display tick instead of blocking the UI thread on every frame.
        if let lastSubmission, lastSubmission.status != .completed && lastSubmission.status != .error {
            return
        }
        lastSubmission = nil
        let now = CACurrentMediaTime()
        let dt = Float(min(max(now - lastFrameTime, 1.0 / 240.0), 1.0 / 20.0))
        lastFrameTime = now

        guard let drawable = view.currentDrawable,
              let renderPassDescriptor = view.currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer()
        else {
            return
        }

        // If paused, render one empty clear frame and then suspend MTKView completely (0% CPU/GPU)
        if !isSnowing {
            if let renderEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) {
                renderEncoder.endEncoding()
            }
            lastSubmission = commandBuffer
            commandBuffer.present(drawable)
            commandBuffer.commit()
            if needsClearFrameBeforePause {
                needsClearFrameBeforePause = false
                view.isPaused = true
                onDidPauseAfterClear?()
            }
            return
        }

        // Keep drawable locked to native screen pixel dimensions (only touch CALayer when size/scale changes)
        let backingScaleCG = view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let currentBounds = view.bounds.size
        if currentBounds != cachedBoundsSize || backingScaleCG != cachedBackingScale {
            cachedBoundsSize = currentBounds
            cachedBackingScale = backingScaleCG
            let expectedSize = Self.nativePixelSize(boundsSize: currentBounds, backingScale: backingScaleCG)
            if view.drawableSize != expectedSize {
                view.layer?.contentsScale = backingScaleCG
                (view.layer as? CAMetalLayer)?.contentsScale = backingScaleCG
                view.drawableSize = expectedSize
                mtkView(view, drawableSizeWillChange: expectedSize)
            }
        }

        let scale = Float(backingScaleCG)
        let mousePos: SIMD2<Float>
        let prevMouse: SIMD2<Float>
        if cursorInteractionEnabled {
            let current = currentMousePositionInPixels(in: view, scale: scale)
            mousePos = current
            prevMouse = lastMousePosition ?? current

            if let prev = lastMousePosition {
                let delta = current - prev
                if simd_length_squared(delta) > 0.01 {
                    let rawVel = delta / max(dt, 0.001)
                    let rawLen = simd_length(rawVel)
                    let clampedSpeed = min(rawLen, 2600.0 * scale)
                    let clampedVel = (rawVel / rawLen) * clampedSpeed
                    smoothedMouseVelocity = simd_mix(smoothedMouseVelocity, clampedVel, SIMD2<Float>(repeating: 0.45))
                } else {
                    smoothedMouseVelocity *= exp(-12.0 * dt)
                }
            } else {
                smoothedMouseVelocity = .zero
            }
            lastMousePosition = current
        } else {
            mousePos = SIMD2<Float>(-10000, -10000)
            prevMouse = mousePos
            smoothedMouseVelocity = .zero
        }

        elapsedTime += dt
        stepAndUploadObstacles(deltaTime: dt)
        if cursorInteractionEnabled && simd_length_squared(mousePos - prevMouse) > 1.0 {
            spawnCursorSweepDebris(prevMouse: prevMouse, mousePos: mousePos, mouseVel: smoothedMouseVelocity, scale: scale)
        }

        let runsAccumulation = accumulationEnabled && weatherMode.supportsAccumulation

        // Only scan the 256-bin bottom heightmap on CPU twice per second when Santa is idle
        if autoSantaEnabled && runsAccumulation && !santaState.isActive && (elapsedTime - lastPeakDriftCheckTime >= 0.5) {
            cachedPeakDrift = peakBottomDrift()
            lastPeakDriftCheckTime = elapsedTime
        }

        let santaStep = santaState.step(
            deltaTime: dt,
            viewportWidth: viewportSize.x,
            scale: scale,
            autoEnabled: autoSantaEnabled && accumulationEnabled,
            peakDrift: cachedPeakDrift,
            supportsAccumulation: weatherMode.supportsAccumulation
        )
        if santaStep.isActive {
            spawnSantaPlowSpray(bladeX: santaStep.bladeX, direction: santaStep.direction, scale: scale)
        }

        let hasActiveDebris = elapsedTime <= debrisActiveUntil

        // Subtle non-strobing atmospheric lightning in Storm mode (respects Eye Comfort & Reduce Motion)
        if weatherMode == .storm && allowLightning {
            if lightningAge < 0 && elapsedTime >= nextLightningTime {
                lightningAge = 0
                lightningPeak = Float.random(in: 0.40...0.62)
                lightningDuration = Float.random(in: 0.75...1.05)
                nextLightningTime = elapsedTime + Float.random(in: 11.0...22.0)
            }
            if lightningAge >= 0 {
                lightningAge += dt
                if lightningAge >= lightningDuration {
                    lightningAge = -1
                    lightningPeak = 0
                    lightningFlash = 0
                } else {
                    lightningFlash = Self.stormLightningEnvelope(
                        age: lightningAge,
                        peak: lightningPeak,
                        duration: lightningDuration,
                        eyeComfort: eyeComfort
                    )
                }
            } else {
                lightningFlash = 0
            }
        } else {
            lightningFlash = 0
            lightningAge = -1
            lightningPeak = 0
        }

        var uniforms = WeatherUniforms(
            viewportSize: viewportSize,
            mousePosition: mousePos,
            prevMousePosition: prevMouse,
            mouseVelocity: smoothedMouseVelocity,
            deltaTime: dt,
            time: elapsedTime,
            windStrength: windStrength,
            cursorRadius: cursorRadiusPoints * scale,
            cursorEnabled: cursorInteractionEnabled ? 1.0 : 0.0,
            backingScale: scale,
            lightningFlash: lightningFlash,
            accumulationEnabled: accumulationEnabled ? 1.0 : 0.0,
            eyeComfort: eyeComfort,
            readingFocusStrength: readingFocusStrength,
            motionScale: motionScale,
            contrastSoftness: contrastSoftness,
            santaActive: santaStep.isActive ? 1.0 : 0.0,
            santaCenterX: santaState.centerX,
            santaDirection: santaStep.direction,
            windowTopsEnabled: windowTopsEnabled ? 1 : 0,
            debrisCount: UInt32(Self.maxDebrisCount),
            particleCount: UInt32(activeParticleCount),
            weatherMode: weatherMode.shaderIndex,
            obstacleCount: UInt32(obstacleCount),
            heightmapBins: UInt32(Self.heightmapBinCount)
        )

        // 1. GPU Compute: Particle Physics + Debris Physics + Accumulation Smoothing
        if let computeEncoder = commandBuffer.makeComputeCommandEncoder() {
            computeEncoder.setComputePipelineState(updatePipeline)
            computeEncoder.setBuffer(particleBuffer, offset: 0, index: 0)
            computeEncoder.setBytes(&uniforms, length: MemoryLayout<WeatherUniforms>.stride, index: 1)
            computeEncoder.setBuffer(obstacleBuffer, offset: 0, index: 2)
            computeEncoder.setBuffer(bottomHeightmapBuffer, offset: 0, index: 3)
            computeEncoder.setBuffer(obstacleCapsBuffer, offset: 0, index: 4)
            computeEncoder.setBuffer(smoothedBottomBuffer, offset: 0, index: 5)

            let threadsPerGroup = min(updatePipeline.maxTotalThreadsPerThreadgroup, 256)
            computeEncoder.dispatchThreads(
                MTLSize(width: activeParticleCount, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: threadsPerGroup, height: 1, depth: 1)
            )

            if hasActiveDebris {
                computeEncoder.setComputePipelineState(updateDebrisPipeline)
                computeEncoder.setBuffer(debrisBuffer, offset: 0, index: 0)
                computeEncoder.setBytes(&uniforms, length: MemoryLayout<WeatherUniforms>.stride, index: 1)
                computeEncoder.setBuffer(obstacleBuffer, offset: 0, index: 2)
                computeEncoder.setBuffer(bottomHeightmapBuffer, offset: 0, index: 3)
                computeEncoder.setBuffer(obstacleCapsBuffer, offset: 0, index: 4)
                computeEncoder.setBuffer(smoothedBottomBuffer, offset: 0, index: 5)

                let debrisGroup = min(updateDebrisPipeline.maxTotalThreadsPerThreadgroup, 128)
                computeEncoder.dispatchThreads(
                    MTLSize(width: Self.maxDebrisCount, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: debrisGroup, height: 1, depth: 1)
                )
            }

            if runsAccumulation {
                computeEncoder.setComputePipelineState(smoothPipeline)
                computeEncoder.setBuffer(bottomHeightmapBuffer, offset: 0, index: 0)
                computeEncoder.setBuffer(smoothedBottomBuffer, offset: 0, index: 1)
                computeEncoder.setBuffer(obstacleCapsBuffer, offset: 0, index: 2)
                computeEncoder.setBuffer(smoothedCapsBuffer, offset: 0, index: 3)
                computeEncoder.setBuffer(obstacleBuffer, offset: 0, index: 4)
                computeEncoder.setBytes(&uniforms, length: MemoryLayout<WeatherUniforms>.stride, index: 5)

                let smoothCount = max(Self.heightmapBinCount, max(obstacleCount, 1))
                let smoothGroup = min(smoothPipeline.maxTotalThreadsPerThreadgroup, 64)
                computeEncoder.dispatchThreads(
                    MTLSize(width: smoothCount, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: smoothGroup, height: 1, depth: 1)
                )
            }
            computeEncoder.endEncoding()
        }

        // 2. GPU Render: Lightning -> Drifts -> Caps -> Falling Particles -> Debris Clumps -> Santa Snowplow
        if let renderEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) {
            if lightningFlash > 0.005 {
                renderEncoder.setRenderPipelineState(atmospherePipeline)
                renderEncoder.setFragmentBytes(&uniforms, length: MemoryLayout<WeatherUniforms>.stride, index: 0)
                renderEncoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            }

            if runsAccumulation {
                renderEncoder.setRenderPipelineState(bottomDriftPipeline)
                renderEncoder.setVertexBytes(&uniforms, length: MemoryLayout<WeatherUniforms>.stride, index: 0)
                renderEncoder.setFragmentBuffer(smoothedBottomBuffer, offset: 0, index: 0)
                renderEncoder.setFragmentBytes(&uniforms, length: MemoryLayout<WeatherUniforms>.stride, index: 1)
                renderEncoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)

                if obstacleCount > 0 {
                    renderEncoder.setRenderPipelineState(obstacleCapPipeline)
                    renderEncoder.setVertexBuffer(obstacleBuffer, offset: 0, index: 0)
                    renderEncoder.setVertexBuffer(smoothedCapsBuffer, offset: 0, index: 1)
                    renderEncoder.setVertexBytes(&uniforms, length: MemoryLayout<WeatherUniforms>.stride, index: 2)
                    renderEncoder.setFragmentBytes(&uniforms, length: MemoryLayout<WeatherUniforms>.stride, index: 0)
                    renderEncoder.drawPrimitives(
                        type: .triangle,
                        vertexStart: 0,
                        vertexCount: 6,
                        instanceCount: obstacleCount
                    )
                }
            }

            renderEncoder.setRenderPipelineState(particlePipeline)
            renderEncoder.setVertexBuffer(particleBuffer, offset: 0, index: 0)
            renderEncoder.setVertexBytes(&uniforms, length: MemoryLayout<WeatherUniforms>.stride, index: 1)
            renderEncoder.setVertexBuffer(obstacleBuffer, offset: 0, index: 2)
            renderEncoder.setFragmentBytes(&uniforms, length: MemoryLayout<WeatherUniforms>.stride, index: 0)
            renderEncoder.drawPrimitives(
                type: .triangle,
                vertexStart: 0,
                vertexCount: 6,
                instanceCount: activeParticleCount
            )

            if hasActiveDebris {
                renderEncoder.setRenderPipelineState(debrisPipeline)
                renderEncoder.setVertexBuffer(debrisBuffer, offset: 0, index: 0)
                renderEncoder.setVertexBytes(&uniforms, length: MemoryLayout<WeatherUniforms>.stride, index: 1)
                renderEncoder.setFragmentBytes(&uniforms, length: MemoryLayout<WeatherUniforms>.stride, index: 0)
                renderEncoder.drawPrimitives(
                    type: .triangle,
                    vertexStart: 0,
                    vertexCount: 6,
                    instanceCount: Self.maxDebrisCount
                )
            }

            if santaStep.isActive, let santaTex = santaTexture {
                renderEncoder.setRenderPipelineState(santaPipeline)
                renderEncoder.setVertexBytes(&uniforms, length: MemoryLayout<WeatherUniforms>.stride, index: 0)
                renderEncoder.setFragmentTexture(santaTex, index: 0)
                renderEncoder.setFragmentBytes(&uniforms, length: MemoryLayout<WeatherUniforms>.stride, index: 0)
                renderEncoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            }
            renderEncoder.endEncoding()
        }

        lastSubmission = commandBuffer
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    private func currentMousePositionInPixels(in view: MTKView, scale: Float) -> SIMD2<Float> {
        guard let window = view.window else {
            return SIMD2<Float>(-10000, -10000)
        }
        let screenPoint = NSEvent.mouseLocation
        let windowPoint = window.convertPoint(fromScreen: screenPoint)
        let viewPoint = view.convert(windowPoint, from: nil)

        let x = Float(viewPoint.x) * scale
        let y = Float(view.bounds.height - viewPoint.y) * scale
        return SIMD2<Float>(x, y)
    }
}
