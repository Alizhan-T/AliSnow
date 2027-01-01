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
    var trailStyle: Float
}

/// Hands out debris slots from the front of the buffer so the GPU only visits slots that can hold live debris.
/// Keeps its own clock, advanced by the same time step that ages debris on the GPU.
struct DebrisSlots {
    /// Extra hold time so a slot is never reused or skipped before the GPU has retired it.
    static let graceSeconds: Double = 0.15

    private var expiry: [Double]
    private var clock: Double = 0
    private var searchStart = 0
    private var overflowIndex = 0
    /// Every live slot is below this index. Zero means there is nothing to simulate or draw.
    private(set) var usedCount = 0

    init(capacity: Int) {
        expiry = Array(repeating: 0, count: capacity)
    }

    mutating func advance(by deltaTime: Float) {
        clock += Double(deltaTime)
        while usedCount > 0 && expiry[usedCount - 1] <= clock {
            usedCount -= 1
        }
        searchStart = 0
    }

    mutating func allocate(life: Float) -> Int {
        while searchStart < usedCount && expiry[searchStart] > clock {
            searchStart += 1
        }
        let slot: Int
        if searchStart < expiry.count {
            slot = searchStart
            searchStart += 1
        } else {
            slot = overflowIndex
            overflowIndex = (overflowIndex + 1) % expiry.count
        }
        expiry[slot] = clock + Double(life) + Self.graceSeconds
        usedCount = max(usedCount, slot + 1)
        return slot
    }

    mutating func removeAll() {
        usedCount = 0
        searchStart = 0
        overflowIndex = 0
    }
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
    var capStride: UInt32 = 1
    var capWorkWidth: UInt32 = 1
    /// 0 = scene hidden, 1 = fully present. Animated by `WeatherTransition`.
    var presence: Float = 1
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
    private nonisolated static let maxCapBins = 128
    private static let maxDebrisCount = 2048
    /// Cache compiled shader library per GPU device so multi-display setups never recompile source redundantly.
    private static var cachedLibraryByDeviceID: [UInt64: (library: MTLLibrary, source: ShaderLoadSource)] = [:]
    private static var cachedSantaTextureByDeviceID: [UInt64: MTLTexture] = [:]
    private static var cachedCursorTexturesByDeviceID: [UInt64: [SeasonalCursorTheme: MTLTexture]] = [:]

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
    private let snowflakePipeline: MTLRenderPipelineState
    private let festiveCursorPipeline: MTLRenderPipelineState
    private let santaTexture: MTLTexture?
    private let seasonalCursorTextures: [SeasonalCursorTheme: MTLTexture]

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
    private var debrisSlots = DebrisSlots(capacity: SnowRenderer.maxDebrisCount)
    private var framePacer = FramePacer()
    private var transition = WeatherTransition()
    private var pendingWeatherMode: WeatherMode?
    private var isFadingOut = false
    var isDrawingScene: Bool { isSnowing || isFadingOut }
    var fadesOutWhenStopped = false
    private var cachedPeakDrift: Float = 0
    private var lastPeakDriftCheckTime: Double = -10
    private var cachedBoundsSize: CGSize = .zero
    private var cachedBackingScale: CGFloat = 0
    private var viewportSize: SIMD2<Float> = .zero
    private var lastFrameTime: CFTimeInterval = CACurrentMediaTime()
    private var clock = SceneClock()
    private var lastMousePosition: SIMD2<Float>?
    private var smoothedMouseVelocity: SIMD2<Float> = .zero

    private var obstacleInterpolator = ObstacleInterpolator(maxCount: SnowRenderer.maxObstacles)
    private var activeSlotIDs: [UInt64] = []
    private var capResampleRawScratch: [UInt32] = Array(repeating: 0, count: SnowRenderer.maxCapBins)
    private var capResampleSmoothScratch: [Float] = Array(repeating: 0, count: SnowRenderer.maxCapBins)
    private var obstacleCount: Int = 0
    private var widestCap = 1
    private var currentEffectiveFPS: Int = AppSettings.defaultTargetFPS
    private var santaState = SantaPlowState()
    private var snowflake = CursorSnowflakeState()
    private var festiveCursor = FestiveCursorState()
    private var lightningFlash: Float = 0
    private var nextLightningTime: Double = 5.0
    // Simulation buffers are shared and persist between frames. The CPU may touch them
    // only once the last GPU submission has finished using them.
    private var lastSubmission: MTLCommandBuffer?
    private var needsClearFrameBeforePause = false
    var onDidPauseAfterClear: (() -> Void)?

    private(set) var weatherMode: WeatherMode = .snow {
        didSet {
            if weatherMode != oldValue {
                if !weatherMode.supportsSantaPlow {
                    santaState.reset()
                }
                clearAccumulation()
                resetSplashTimers()
            }
        }
    }

    /// Lets the current weather leave before the next one arrives. Switches at once when nothing is on screen.
    func requestWeatherMode(_ mode: WeatherMode) {
        guard mode != weatherMode else {
            if pendingWeatherMode != nil {
                pendingWeatherMode = nil
                // While switching off, returning to the old weather must not cancel the fade-out.
                if !isFadingOut { transition.enter() }
                recalculateActiveParticles()
            }
            return
        }
        guard isSnowing, mtkView?.isPaused == false, transition.presence > 0.02 else {
            pendingWeatherMode = nil
            transition.restart()
            weatherMode = mode
            return
        }
        if pendingWeatherMode == nil {
            transition.leave(over: WeatherTransition.switchSeconds)
        }
        pendingWeatherMode = mode
    }

    private func finishTransitionIfNeeded() {
        guard transition.isLeaving, transition.presence <= 0 else { return }
        if isFadingOut {
            isFadingOut = false
            resetCursorState()
        } else if let next = pendingWeatherMode {
            pendingWeatherMode = nil
            transition.restart()
            weatherMode = next
        }
    }

    private func resetCursorState() {
        lastMousePosition = nil
        smoothedMouseVelocity = .zero
        snowflake.reset()
        festiveCursor.reset()
    }

    var isSnowing: Bool = true {
        didSet {
            guard isSnowing != oldValue else { return }
            if isSnowing {
                if !isFadingOut { resetCursorState() }
                isFadingOut = false
                transition.enter()
                lastFrameTime = CACurrentMediaTime()
                needsClearFrameBeforePause = false
                mtkView?.isPaused = false
            } else if mtkView?.window?.isVisible == false {
                cancelPendingClearAndPause()
            } else if fadesOutWhenStopped && mtkView?.isPaused == false && transition.presence > 0 {
                // Keep drawing until the scene has faded, then fall through to the clear frame below.
                isFadingOut = true
                transition.leave(over: WeatherTransition.stopSeconds)
                needsClearFrameBeforePause = true
            } else {
                resetCursorState()
                transition.restart()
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
    private var isSnowMode: Bool { weatherMode == .snow || weatherMode == .blizzard }
    private var supportsSolidDebris: Bool { weatherMode.supportsAccumulation && weatherMode.accumulationStyle != .splash }
    private var capStride: Int { isSnowMode ? Self.maxCapBins : 1 }
    private var cursorRadiusPoints: Float { isSnowMode ? 18 : 135 }
    var eyeComfort: Float = 0.35
    var readingFocusStrength: Float = 1.0
    var motionScale: Float = 1.0
    var contrastSoftness: Float = 0.0
    var allowLightning: Bool = true
    var autoSantaEnabled: Bool = true
    /// A smaller optional ice-crystal snowflake floats after the pointer in Snow and Blizzard modes.
    var cursorSnowflakeEnabled: Bool = false {
        didSet {
            if !cursorSnowflakeEnabled { snowflake.reset() }
        }
    }
    /// Seasonal cursor charm (Santa hat, mini umbrella, sakura blossom, maple leaf, moon).
    var newYearCursorEnabled: Bool = true
    /// Weather-matched particle trail streaming from the cursor.
    var cursorTrailEnabled: Bool = true
    /// Lowers the frame rate while the pointer and windows are still.
    var adaptiveFrameRateEnabled: Bool = true
    var intensityMultiplier: Double = 1.0 {
        didSet { recalculateActiveParticles() }
    }
    var intensity: Double = 0.60 {
        didSet { recalculateActiveParticles() }
    }

    private func recalculateActiveParticles() {
        // The next mode's intensity must not change the density of the weather that is still leaving.
        guard pendingWeatherMode == nil else { return }
        let clamped = max(0.08, min(1.0, intensity * intensityMultiplier))
        let modeScale: Double = (weatherMode == .fireflies) ? 0.14 : 1.0
        activeParticleCount = max(40, Int(Double(maxParticleCount) * clamped * modeScale))
    }

    var activeParticlesReadout: Int { activeParticleCount }
    var trackedObstaclesReadout: Int { obstacleCount }
    var effectiveFPSReadout: Int { currentEffectiveFPS }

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
        let snowflakeVert = try Self.requireFunction("cursorSnowflakeVertex", from: library)
        let snowflakeFrag = try Self.requireFunction("cursorSnowflakeFragment", from: library)
        let festiveVert = try Self.requireFunction("festiveCursorVertex", from: library)
        let festiveFrag = try Self.requireFunction("festiveCursorFragment", from: library)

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
            self.snowflakePipeline = try Self.makeAlphaBlendedPipeline(
                device: device, vertex: snowflakeVert, fragment: snowflakeFrag, pixelFormat: mtkView.colorPixelFormat
            )
            self.festiveCursorPipeline = try Self.makeAlphaBlendedPipeline(
                device: device, vertex: festiveVert, fragment: festiveFrag, pixelFormat: mtkView.colorPixelFormat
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

        if let cachedMap = Self.cachedCursorTexturesByDeviceID[device.registryID] {
            self.seasonalCursorTextures = cachedMap
        } else {
            var textures: [SeasonalCursorTheme: MTLTexture] = [:]
            for theme in SeasonalCursorTheme.allCases {
                if let tex = FestiveCursorSprite.makeTexture(device: device, theme: theme) {
                    textures[theme] = tex
                }
            }
            Self.cachedCursorTexturesByDeviceID[device.registryID] = textures
            self.seasonalCursorTextures = textures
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
                length: MemoryLayout<UInt32>.stride * Self.maxObstacles * Self.maxCapBins,
                options: .storageModeShared
              ),
              let capsSmoothBuf = device.makeBuffer(
                length: MemoryLayout<Float>.stride * Self.maxObstacles * Self.maxCapBins,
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

        clearAccumulation()
        mtkView.preferredFramesPerSecond = AppSettings.defaultTargetFPS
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
        currentEffectiveFPS = resolved
        applyFrameRate()
    }

    private func applyFrameRate() {
        guard let view = mtkView else { return }
        let next = adaptiveFrameRateEnabled
            ? framePacer.frameRate(target: currentEffectiveFPS, mode: weatherMode)
            : currentEffectiveFPS
        if view.preferredFramesPerSecond != next {
            view.preferredFramesPerSecond = next
        }
    }

    func summonSanta() {
        guard weatherMode.supportsSantaPlow else { return }
        framePacer.noteActivity(now: CACurrentMediaTime())
        let scale = Float(mtkView?.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
        santaState.summon(viewportWidth: viewportSize.x, scale: scale)
    }

    /// True when a window in front of stacking position `zOrder` covers the point.
    private func isCovered(_ point: SIMD2<Float>, zOrder: Float, rects: UnsafeMutablePointer<ObstacleRect>) -> Bool {
        for index in 0..<obstacleCount {
            let rect = rects[index]
            guard rect.kind < 0.5, rect.weight > 0.5, rect.zOrder < zOrder - 0.5 else { continue }
            let b = rect.bounds
            if point.x > b.x && point.x < b.x + b.z && point.y > b.y + 1 && point.y < b.y + b.w { return true }
        }
        return false
    }

    func updateObstacles(_ obstacles: [TrackedObstacle], avalanches: Bool = true) {
        let scale = Float(mtkView?.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
        let events = obstacleInterpolator.updateTargets(obstacles, rapidMoveThresholdPx: 32.0 * scale)

        guard avalanches && isSnowing && accumulationEnabled && weatherMode.supportsAccumulation && !events.isEmpty else {
            return
        }

        finishSharedBufferWork()
        let rects = obstacleBuffer.contents().assumingMemoryBound(to: ObstacleRect.self)
        let raw = obstacleCapsBuffer.contents().assumingMemoryBound(to: UInt32.self)
        let smooth = smoothedCapsBuffer.contents().assumingMemoryBound(to: Float.self)
        for event in events {
            let id: UInt64
            let bounds: SIMD4<Float>
            let impulse: SIMD2<Float>
            let fraction: Float
            switch event {
            case .disappeared(let key, let rect):
                (id, bounds, impulse, fraction) = (key, rect, SIMD2<Float>(0, 28 * scale), 1)
            case .movedRapidly(let key, let rect, let velocity):
                let vx = max(-240 * scale, min(240 * scale, velocity.x * 2.5))
                (id, bounds, impulse, fraction) = (key, rect, SIMD2<Float>(vx, 15 * scale), 0.4)
            }
            guard let slot = activeSlotIDs.firstIndex(of: id), windowTopsEnabled || rects[slot].kind >= 0.5 else { continue }
            let bins = min(Int(rects[slot].capBins), capStride)
            let start = slot * capStride
            var total: Float = 0
            for index in start ..< start + bins {
                let depth = min(1, max(smooth[index], Float(raw[index]) / 100_000))
                total += depth
                let remaining = depth * (1 - fraction)
                raw[index] = UInt32(remaining * 100_000)
                smooth[index] = remaining
            }
            let released = total / Float(bins) * fraction
            if released > 0.032 && supportsSolidDebris {
                spawnWindowAvalanche(bounds: bounds, fullness: released, velocityImpulse: impulse, scale: scale, canRedeposit: true)
            }
        }
    }

    private func spawnDebris(
        position: SIMD2<Float>,
        velocity: SIMD2<Float>,
        sizePoints: Float,
        life: Float,
        canRedeposit: Bool,
        trailStyle: Float = 0
    ) {
        let ptr = debrisBuffer.contents().bindMemory(to: SnowDebris.self, capacity: Self.maxDebrisCount)
        let idx = debrisSlots.allocate(life: life)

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
            trailStyle: trailStyle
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
        guard cursorInteractionEnabled && accumulationEnabled && supportsSolidDebris else { return }
        let stepDist = simd_length(mousePos - prevMouse)
        let speed = simd_length(mouseVel)
        guard stepDist > 2.0 * scale || speed > 40.0 * scale else { return }

        let speedNorm = min(max(speed / (650.0 * scale), stepDist / (30.0 * scale)), 1.0)
        let samples = max(1, min(6, Int(ceil(stepDist / (24.0 * scale)))))

        let radius = cursorRadiusPoints * scale
        let maxDrift: Float = (isSnowMode ? 64 : 24) * scale
        let floorRadius = isSnowMode ? radius : radius * 0.75
        let bottom = smoothedBottomBuffer.contents().assumingMemoryBound(to: Float.self)
        let caps = smoothedCapsBuffer.contents().assumingMemoryBound(to: Float.self)
        let rects = obstacleBuffer.contents().assumingMemoryBound(to: ObstacleRect.self)
        for sample in 1...samples {
            let t = Float(sample) / Float(samples)
            let point = prevMouse + (mousePos - prevMouse) * t
            guard point.x >= 0, point.x < viewportSize.x, point.y >= 0, point.y <= viewportSize.y else { continue }
            if point.y >= viewportSize.y - maxDrift - floorRadius {
                let bin = min(Int(point.x / viewportSize.x * Float(Self.heightmapBinCount)), Self.heightmapBinCount - 1)
                let depth = bottom[bin]
                let top = viewportSize.y - depth * maxDrift
                if depth > 0.025 && point.y >= top - floorRadius {
                    spawnBrushPowder(at: SIMD2<Float>(point.x, top), velocity: mouseVel.x, speed: speedNorm, scale: scale)
                }
            }
            for slot in 0..<obstacleCount {
                let rect = rects[slot]
                guard windowTopsEnabled || rect.kind >= 0.5 else { continue }
                let b = rect.bounds
                let x = max(b.x, min(b.x + b.z, point.x))
                let hitRadius = isSnowMode ? radius : radius * 0.62
                guard abs(point.x - x) <= hitRadius, abs(point.y - b.y) <= hitRadius + 17 * scale else { continue }
                let bins = min(Int(rect.capBins), capStride)
                let bin = min(Int((x - b.x) / max(1, b.z) * Float(bins)), bins - 1)
                let depth = caps[slot * capStride + bin]
                let y = max(b.y - depth * 16 * scale, min(b.y, point.y))
                let contact = SIMD2<Float>(x, y)
                if depth > 0.03 && simd_distance_squared(point, contact) <= hitRadius * hitRadius
                    && !isCovered(SIMD2<Float>(x, b.y), zOrder: rect.zOrder, rects: rects) {
                    spawnBrushPowder(at: contact, velocity: mouseVel.x, speed: speedNorm, scale: scale)
                }
            }
        }
    }

    private func spawnBrushPowder(at contact: SIMD2<Float>, velocity: Float, speed: Float, scale: Float) {
        for _ in 0..<(2 + Int(speed * 3)) {
            spawnDebris(position: contact + SIMD2<Float>(Float.random(in: -4...4) * scale, 0),
                        velocity: SIMD2<Float>(velocity * 0.4 + Float.random(in: -60...60) * scale, -Float.random(in: 85...210) * scale),
                        sizePoints: Float.random(in: 1.5...3.8), life: Float.random(in: 0.45...0.85), canRedeposit: false)
        }
    }

    /// Soft snowflakes drift off the trailing edge of the flying cursor snowflake.
    private func spawnSnowflakeDust(deltaTime dt: Float, scale: Float) {
        guard cursorSnowflakeEnabled && isSnowMode else { return }
        let count = snowflake.dustToShed(deltaTime: dt, scale: scale, motionScale: motionScale)
        guard count > 0 else { return }
        let origin = snowflake.dustOrigin(scale: scale)
        let radius = CursorSnowflakeState.radiusPoints * scale * 0.55
        let velocity = snowflake.velocity
        for _ in 0..<count {
            let jitter = SIMD2<Float>(Float.random(in: -0.55...0.55), Float.random(in: -0.35...0.35)) * radius
            let kick = SIMD2<Float>(Float.random(in: -38...38), Float.random(in: -12...46)) * scale
            spawnDebris(
                position: origin + jitter,
                velocity: velocity * Float.random(in: 0.04...0.14) + kick,
                sizePoints: Float.random(in: 1.4...2.8),
                life: Float.random(in: 0.9...1.65),
                canRedeposit: false,
                trailStyle: 1.0
            )
        }
    }

    /// Streams weather-matched seasonal particles (snowflakes, umbrella droplets, sakura petals,
    /// autumn leaves, or floating fireflies) and subtle accent sparkles directly from the cursor.
    private func spawnCursorSnowAndSparkles(deltaTime dt: Float, scale: Float, emitPrimary: Bool, emitSparkles: Bool) {
        let start = festiveCursor.hasPreviousPointer ? festiveCursor.previousPointer : festiveCursor.pointer
        let end = festiveCursor.pointer
        let cursorVel = festiveCursor.velocity

        if emitPrimary {
            let count = festiveCursor.snowFlakesToEmit(deltaTime: dt, scale: scale, motionScale: motionScale)
            for i in 0..<count {
                let t = count > 1 ? (Float(i) + Float.random(in: 0...1)) / Float(count) : Float.random(in: 0...1)
                let spawnAroundCrystal = isSnowMode && snowflake.isVisible && Float.random(in: 0...1) < 0.28
                let basePos: SIMD2<Float>
                let vel: SIMD2<Float>
                let sizePt: Float
                let life: Float
                let style: Float

                switch weatherMode {
                case .snow, .blizzard:
                    if spawnAroundCrystal {
                        basePos = snowflake.position + SIMD2<Float>(
                            Float.random(in: -14...14),
                            Float.random(in: -8...12)
                        ) * scale
                    } else {
                        basePos = start + (end - start) * t + SIMD2<Float>(
                            Float.random(in: -10...18),
                            Float.random(in: 2...16)
                        ) * scale
                    }
                    let drift = SIMD2<Float>(Float.random(in: -44...44), Float.random(in: 28...86)) * scale
                    vel = cursorVel * Float.random(in: 0.02...0.08) + drift
                    sizePt = Float.random(in: 1.3...3.1)
                    life = Float.random(in: 0.95...1.95)
                    style = 1.0

                case .rain, .storm:
                    // Droplets drip off the left and right scallops of the mini umbrella canopy
                    let side: Float = Bool.random() ? -1.0 : 1.0
                    basePos = start + (end - start) * t + SIMD2<Float>(
                        6.5 + side * Float.random(in: 7...13),
                        Float.random(in: -9...(-4))
                    ) * scale
                    let fall = weatherMode == .storm ? Float.random(in: 110...210) : Float.random(in: 65...140)
                    vel = cursorVel * 0.04 + SIMD2<Float>(side * Float.random(in: 8...32) + windStrength * 28, fall) * scale
                    sizePt = Float.random(in: 1.4...2.6)
                    life = Float.random(in: 0.55...1.05)
                    style = 3.0

                case .sakura:
                    basePos = start + (end - start) * t + SIMD2<Float>(
                        Float.random(in: -8...18),
                        Float.random(in: -8...12)
                    ) * scale
                    let drift = SIMD2<Float>(Float.random(in: -48...48), Float.random(in: 16...54)) * scale
                    vel = cursorVel * Float.random(in: 0.03...0.09) + drift
                    sizePt = Float.random(in: 1.8...3.4)
                    life = Float.random(in: 1.25...2.35)
                    style = 4.0

                case .autumn:
                    basePos = start + (end - start) * t + SIMD2<Float>(
                        Float.random(in: -8...18),
                        Float.random(in: -6...12)
                    ) * scale
                    let drift = SIMD2<Float>(Float.random(in: -52...52), Float.random(in: 20...64)) * scale
                    vel = cursorVel * Float.random(in: 0.03...0.09) + drift
                    sizePt = Float.random(in: 2.0...3.8)
                    life = Float.random(in: 1.25...2.30)
                    style = 5.0

                case .fireflies:
                    basePos = start + (end - start) * t + SIMD2<Float>(
                        Float.random(in: -10...20),
                        Float.random(in: -14...10)
                    ) * scale
                    let drift = SIMD2<Float>(Float.random(in: -34...34), Float.random(in: -36...14)) * scale
                    vel = cursorVel * Float.random(in: 0.02...0.07) + drift
                    sizePt = Float.random(in: 1.6...3.2)
                    life = Float.random(in: 1.10...2.20)
                    style = 6.0
                }

                spawnDebris(
                    position: basePos,
                    velocity: vel,
                    sizePoints: sizePt,
                    life: life,
                    canRedeposit: false,
                    trailStyle: style
                )
            }
        }

        if emitSparkles {
            let count = festiveCursor.festiveSparklesToEmit(deltaTime: dt, scale: scale, motionScale: motionScale)
            for i in 0..<count {
                let t = count > 1 ? Float(i) / Float(count) : Float.random(in: 0...1)
                let basePos = start + (end - start) * t + SIMD2<Float>(
                    Float.random(in: -2...18),
                    Float.random(in: -10...10)
                ) * scale
                let drift = SIMD2<Float>(
                    Float.random(in: -30...30),
                    Float.random(in: -12...36)
                ) * scale
                spawnDebris(
                    position: basePos,
                    velocity: cursorVel * 0.04 + drift,
                    sizePoints: Float.random(in: 1.3...2.6),
                    life: Float.random(in: 0.50...1.00),
                    canRedeposit: false,
                    trailStyle: 2.0
                )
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

    nonisolated static func capBinCount(widthPixels: Float, scale: Float) -> UInt32 {
        let safeScale = max(scale, 1.0)
        return UInt32(max(1, min(Self.maxCapBins, Int(ceil(widthPixels / (10.0 * safeScale))))))
    }

    nonisolated static func resampleCapValues(_ source: [Float], toCount targetCount: Int) -> [Float] {
        let to = max(1, min(Self.maxCapBins, targetCount))
        guard !source.isEmpty else { return Array(repeating: 0, count: to) }
        let from = source.count
        var result = Array(repeating: Float(0), count: to)
        for i in 0..<to {
            let pos = (Float(i) + 0.5) / Float(to) * Float(from) - 0.5
            let lo = max(0, min(from - 1, Int(floor(pos))))
            let hi = max(0, min(from - 1, lo + 1))
            let frac = max(0, min(1, pos - Float(lo)))
            result[i] = source[lo] + (source[hi] - source[lo]) * frac
        }
        return result
    }

    private func resampleCapRow(slot: Int, fromBins: Int, toBins: Int) {
        let from = max(1, min(capStride, fromBins))
        let to = max(1, min(capStride, toBins))
        guard from != to, capStride > 1 else { return }

        let base = slot * capStride
        let rawPtr = obstacleCapsBuffer.contents().assumingMemoryBound(to: UInt32.self)
        let smoothPtr = smoothedCapsBuffer.contents().assumingMemoryBound(to: Float.self)

        for i in 0..<from {
            capResampleRawScratch[i] = rawPtr[base + i]
            capResampleSmoothScratch[i] = smoothPtr[base + i]
        }

        for i in 0..<to {
            let pos = (Float(i) + 0.5) / Float(to) * Float(from) - 0.5
            let lo = max(0, min(from - 1, Int(floor(pos))))
            let hi = max(0, min(from - 1, lo + 1))
            let frac = max(0, min(1, pos - Float(lo)))

            let rawLo = Float(capResampleRawScratch[lo])
            let rawHi = Float(capResampleRawScratch[hi])
            rawPtr[base + i] = UInt32(max(0, rawLo + (rawHi - rawLo) * frac))

            let smoothLo = capResampleSmoothScratch[lo]
            let smoothHi = capResampleSmoothScratch[hi]
            smoothPtr[base + i] = smoothLo + (smoothHi - smoothLo) * frac
        }

        if to < capStride {
            for i in to..<capStride {
                rawPtr[base + i] = 0
                smoothPtr[base + i] = 0
            }
        }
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
        let scale = max(Float(cachedBackingScale), 1)
        widestCap = 1
        // The interpolator retains surviving IDs in order and appends new IDs.
        // Compaction only moves rows to lower slots, so unread rows remain intact.
        for i in 0..<count {
            let entry = entries[i]
            var rect = entry.current
            let desiredBins = Self.capBinCount(widthPixels: rect.bounds.z, scale: scale)
            if i < activeSlotIDs.count && activeSlotIDs[i] == entry.id {
                let existingBins = dst[i].capBins
                if existingBins > 0 && existingBins != desiredBins && capStride > 1 {
                    resampleCapRow(slot: i, fromBins: Int(existingBins), toBins: Int(desiredBins))
                }
                rect.capBins = desiredBins
            } else {
                let oldSlot = activeSlotIDs[i...].firstIndex(of: entry.id)
                let bytes = capStride * MemoryLayout<Float>.stride
                for buffer in [obstacleCapsBuffer, smoothedCapsBuffer] {
                    let target = buffer.contents().advanced(by: i * bytes)
                    if let oldSlot {
                        memcpy(target, buffer.contents().advanced(by: oldSlot * bytes), bytes)
                    } else {
                        memset(target, 0, bytes)
                    }
                }
                if let oldSlot {
                    let existingBins = dst[oldSlot].capBins
                    if existingBins > 0 && existingBins != desiredBins && capStride > 1 {
                        resampleCapRow(slot: i, fromBins: Int(existingBins), toBins: Int(desiredBins))
                    }
                }
                rect.capBins = desiredBins
                if i < activeSlotIDs.count {
                    activeSlotIDs[i] = entry.id
                } else {
                    activeSlotIDs.append(entry.id)
                }
            }
            widestCap = max(widestCap, Int(rect.capBins))
            dst[i] = rect
        }
        if activeSlotIDs.count > count { activeSlotIDs.removeLast(activeSlotIDs.count - count) }
        obstacleCount = count
    }

    func clearAccumulation(animated: Bool = false) {
        finishSharedBufferWork()
        if animated { framePacer.noteActivity(now: CACurrentMediaTime()) }
        if animated && isSnowing && viewportSize.x > 1 && supportsSolidDebris {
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
            let smoothCaps = smoothedCapsBuffer.contents().assumingMemoryBound(to: Float.self)
            for i in 0..<obstacleCount {
                if !windowTopsEnabled && obsPtr[i].kind < 0.5 { continue }
                let bins = min(Int(obsPtr[i].capBins), capStride)
                let row = UnsafeBufferPointer(start: smoothCaps.advanced(by: i * capStride), count: bins)
                let mean = row.reduce(0, +) / Float(bins)
                guard mean > 0.04 else { continue }
                spawnWindowAvalanche(
                    bounds: obsPtr[i].bounds,
                    fullness: mean,
                    velocityImpulse: SIMD2<Float>(160.0 * scale, -120.0 * scale),
                    scale: scale,
                    canRedeposit: false
                )
            }
        }

        if !animated {
            memset(debrisBuffer.contents(), 0, debrisBuffer.length)
            debrisSlots.removeAll()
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
        // Recalculate active particle count for mode (e.g. fireflies uses fewer, larger glowing orbs)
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
        cachedBoundsSize = boundsSize
        cachedBackingScale = targetScale
        let backingSize = view.window != nil ? view.convertToBacking(boundsSize) : Self.nativePixelSize(boundsSize: boundsSize, backingScale: targetScale)
        let nativeSize = CGSize(width: max(1, round(backingSize.width)), height: max(1, round(backingSize.height)))
        if view.drawableSize != nativeSize {
            view.drawableSize = nativeSize
            mtkView(view, drawableSizeWillChange: nativeSize)
        }
    }

    func cancelPendingClearAndPause() {
        isFadingOut = false
        resetCursorState()
        transition.restart()
        needsClearFrameBeforePause = false
        mtkView?.isPaused = true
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
        transition.step(deltaTime: dt)
        finishTransitionIfNeeded()
        let drawsScene = isDrawingScene

        // Keep drawable locked to native screen pixel dimensions BEFORE acquiring currentDrawable
        // so the drawable texture and viewportSize match on display resize/scale-change frames.
        let backingScaleCG = view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        if drawsScene {
            let currentBounds = view.bounds.size
            if currentBounds.width > 1, currentBounds.height > 1,
               currentBounds != cachedBoundsSize || backingScaleCG != cachedBackingScale {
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
        }

        guard let drawable = view.currentDrawable,
              let renderPassDescriptor = view.currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer()
        else {
            if !isSnowing && needsClearFrameBeforePause && view.window?.occlusionState.contains(.visible) == false {
                cancelPendingClearAndPause()
                onDidPauseAfterClear?()
            }
            return
        }

        // If paused, render one empty clear frame and then suspend MTKView completely (0% CPU/GPU)
        if !drawsScene {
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

        let scale = Float(backingScaleCG)
        let showsSnowflake = cursorSnowflakeEnabled && isSnowMode
        let showsFestiveCursor = newYearCursorEnabled
        let showsCursorTrail = cursorTrailEnabled
        let pointer = (cursorInteractionEnabled || showsSnowflake || showsFestiveCursor || showsCursorTrail)
            ? currentMousePositionInPixels(in: view, scale: scale)
            : nil
        if showsSnowflake || snowflake.isVisible {
            snowflake.step(
                cursor: showsSnowflake ? pointer : nil,
                deltaTime: dt,
                scale: scale,
                motionScale: motionScale
            )
        }
        if showsFestiveCursor || showsCursorTrail || festiveCursor.isVisible || festiveCursor.isHatVisible {
            festiveCursor.step(
                cursor: (showsFestiveCursor || showsCursorTrail) ? pointer : nil,
                showHat: showsFestiveCursor,
                deltaTime: dt,
                scale: scale,
                motionScale: motionScale
            )
        }

        let mousePos: SIMD2<Float>
        let prevMouse: SIMD2<Float>
        if cursorInteractionEnabled, let current = pointer {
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
            lastMousePosition = nil
            smoothedMouseVelocity = .zero
        }

        clock.advance(by: dt)
        debrisSlots.advance(by: dt)
        framePacer.update(
            now: now,
            pointer: pointer,
            sceneIsBusy: !obstacleInterpolator.isSettled || santaState.isActive || transition.isRunning
        )
        applyFrameRate()
        stepAndUploadObstacles(deltaTime: dt)
        spawnSnowflakeDust(deltaTime: dt, scale: scale)
        spawnCursorSnowAndSparkles(
            deltaTime: dt,
            scale: scale,
            emitPrimary: showsCursorTrail,
            emitSparkles: showsCursorTrail
        )
        if cursorInteractionEnabled && simd_length_squared(mousePos - prevMouse) > 1.0 {
            spawnCursorSweepDebris(prevMouse: prevMouse, mousePos: mousePos, mouseVel: smoothedMouseVelocity, scale: scale)
        }

        let runsAccumulation = accumulationEnabled && weatherMode.supportsAccumulation

        // Only scan the 256-bin bottom heightmap on CPU twice per second when Santa is idle in Snow/Blizzard
        let supportsSanta = weatherMode.supportsSantaPlow
        let allowAutoPlow = autoSantaEnabled && accumulationEnabled && supportsSanta
        if allowAutoPlow && !santaState.isActive && (clock.elapsed - lastPeakDriftCheckTime >= 0.5) {
            cachedPeakDrift = peakBottomDrift()
            lastPeakDriftCheckTime = clock.elapsed
        }

        let santaStep = santaState.step(
            deltaTime: dt,
            viewportWidth: viewportSize.x,
            scale: scale,
            autoEnabled: allowAutoPlow,
            peakDrift: cachedPeakDrift,
            supportsAccumulation: supportsSanta
        )
        if santaStep.isActive && accumulationEnabled && supportsSanta {
            spawnSantaPlowSpray(bladeX: santaStep.bladeX, direction: santaStep.direction, scale: scale)
        }

        let liveDebrisCount = debrisSlots.usedCount
        let hasActiveDebris = liveDebrisCount > 0

        // Occasional realistic lightning flash in Storm mode (disabled automatically under Reduce Motion)
        if weatherMode == .storm && allowLightning {
            if clock.elapsed >= nextLightningTime {
                lightningFlash = Float.random(in: 0.72...1.0)
                nextLightningTime = clock.elapsed + Double.random(in: 5.5...13.0)
            } else {
                lightningFlash *= exp(-6.8 * dt)
                if lightningFlash < 0.004 { lightningFlash = 0 }
            }
        } else {
            lightningFlash = 0
        }

        let capWorkWidth = min(widestCap, capStride)
        var uniforms = WeatherUniforms(
            viewportSize: viewportSize,
            mousePosition: mousePos,
            prevMousePosition: prevMouse,
            mouseVelocity: smoothedMouseVelocity,
            deltaTime: dt,
            time: clock.shaderTime,
            windStrength: windStrength,
            cursorRadius: cursorRadiusPoints * scale,
            cursorEnabled: lastMousePosition != nil ? 1.0 : 0.0,
            backingScale: scale,
            lightningFlash: lightningFlash * transition.presence,
            accumulationEnabled: accumulationEnabled ? 1.0 : 0.0,
            eyeComfort: eyeComfort,
            readingFocusStrength: readingFocusStrength,
            motionScale: motionScale,
            contrastSoftness: contrastSoftness,
            santaActive: (santaStep.isActive && supportsSanta) ? 1.0 : 0.0,
            santaCenterX: santaState.centerX,
            santaDirection: santaStep.direction,
            windowTopsEnabled: windowTopsEnabled ? 1 : 0,
            debrisCount: UInt32(liveDebrisCount),
            particleCount: UInt32(activeParticleCount),
            weatherMode: weatherMode.shaderIndex,
            obstacleCount: UInt32(obstacleCount),
            heightmapBins: UInt32(Self.heightmapBinCount),
            capStride: UInt32(capStride),
            capWorkWidth: UInt32(capWorkWidth),
            presence: transition.presence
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
                    MTLSize(width: liveDebrisCount, height: 1, depth: 1),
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

                let smoothCount = max(Self.heightmapBinCount, obstacleCount * capWorkWidth)
                let smoothGroup = min(smoothPipeline.maxTotalThreadsPerThreadgroup, 64)
                computeEncoder.dispatchThreads(
                    MTLSize(width: smoothCount, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: smoothGroup, height: 1, depth: 1)
                )
            }
            computeEncoder.endEncoding()
        }

        // 2. GPU Render: Lightning -> Drifts -> Caps -> Falling Particles -> Debris Clumps -> Santa Snowplow -> Cursor Snowflake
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
                    renderEncoder.setFragmentBuffer(obstacleBuffer, offset: 0, index: 1)
                    renderEncoder.drawPrimitives(
                        type: .triangleStrip,
                        vertexStart: 0,
                        vertexCount: (capWorkWidth + 1) * 2,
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
                    instanceCount: liveDebrisCount
                )
            }

            if santaStep.isActive && supportsSanta, let santaTex = santaTexture {
                renderEncoder.setRenderPipelineState(santaPipeline)
                renderEncoder.setVertexBytes(&uniforms, length: MemoryLayout<WeatherUniforms>.stride, index: 0)
                renderEncoder.setFragmentTexture(santaTex, index: 0)
                renderEncoder.setFragmentBytes(&uniforms, length: MemoryLayout<WeatherUniforms>.stride, index: 0)
                renderEncoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            }

            if snowflake.isVisible {
                var snowflakeUniforms = snowflake.uniforms(
                    viewportSize: viewportSize,
                    scale: scale,
                    contrastSoftness: contrastSoftness,
                    time: clock.shaderTime,
                    motionScale: motionScale
                )
                snowflakeUniforms.visibility *= transition.presence
                renderEncoder.setRenderPipelineState(snowflakePipeline)
                renderEncoder.setVertexBytes(&snowflakeUniforms, length: MemoryLayout<SnowflakeUniforms>.stride, index: 0)
                renderEncoder.setFragmentBytes(&snowflakeUniforms, length: MemoryLayout<SnowflakeUniforms>.stride, index: 0)
                renderEncoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            }

            if festiveCursor.isHatVisible,
               let cursorTex = seasonalCursorTextures[SeasonalCursorTheme.forMode(weatherMode)] {
                var cursorUniforms = festiveCursor.uniforms(
                    viewportSize: viewportSize,
                    scale: scale,
                    contrastSoftness: contrastSoftness,
                    time: clock.shaderTime,
                    weatherMode: weatherMode
                )
                cursorUniforms.visibility *= transition.presence
                renderEncoder.setRenderPipelineState(festiveCursorPipeline)
                renderEncoder.setVertexBytes(&cursorUniforms, length: MemoryLayout<FestiveCursorUniforms>.stride, index: 0)
                renderEncoder.setFragmentTexture(cursorTex, index: 0)
                renderEncoder.setFragmentBytes(&cursorUniforms, length: MemoryLayout<FestiveCursorUniforms>.stride, index: 0)
                renderEncoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            }
            renderEncoder.endEncoding()
        }

        lastSubmission = commandBuffer
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    private func currentMousePositionInPixels(in view: MTKView, scale: Float) -> SIMD2<Float>? {
        guard let window = view.window else { return nil }
        let windowPoint = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        let point = view.convert(windowPoint, from: nil)
        guard view.bounds.contains(point) else { return nil }
        let y = view.isFlipped ? point.y - view.bounds.minY : view.bounds.maxY - point.y
        return SIMD2<Float>(Float(point.x - view.bounds.minX) * scale, Float(y) * scale)
    }
}
