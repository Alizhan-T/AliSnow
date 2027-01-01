import AppKit
import Foundation
import IOKit.graphics

struct ComfortEnvironment: Equatable, Sendable {
    var hourOfDay: Int
    var displayBrightness: Double?
    var reduceMotion: Bool
    var lowPowerMode: Bool
}

struct EffectiveComfortState: Equatable, Sendable {
    var eyeComfort: Double
    var contrastSoftness: Double
    var motionScale: Double
    var intensityMultiplier: Double
    var allowLightning: Bool
    var activeReasons: [String]
}

enum ComfortPolicy {
    static func isNightHour(_ hour: Int) -> Bool {
        hour >= 21 || hour < 7
    }

    static func evaluate(
        comfortModeEnabled: Bool,
        userEyeComfort: Double,
        autoComfortEnabled: Bool,
        environment: ComfortEnvironment
    ) -> EffectiveComfortState {
        let baseComfort = comfortModeEnabled ? max(0.0, min(1.0, userEyeComfort)) : 0.0
        var eyeComfort = baseComfort
        var contrastSoftness = comfortModeEnabled ? baseComfort * 0.45 : 0.0
        var motionScale = comfortModeEnabled ? (1.0 - baseComfort * 0.25) : 1.0
        var intensityMultiplier = 1.0
        var allowLightning = true
        var reasons: [String] = []

        if autoComfortEnabled {
            if isNightHour(environment.hourOfDay) {
                eyeComfort = max(eyeComfort, 0.52)
                contrastSoftness = max(contrastSoftness, 0.35)
                intensityMultiplier *= 0.82
                reasons.append("Night")
            }

            if let brightness = environment.displayBrightness, brightness < 0.35 {
                let darkness = (0.35 - max(0.0, brightness)) / 0.35
                eyeComfort = max(eyeComfort, 0.45 + darkness * 0.30)
                contrastSoftness = max(contrastSoftness, 0.28 + darkness * 0.25)
                intensityMultiplier *= (1.0 - darkness * 0.18)
                reasons.append("Low Brightness")
            }

            if environment.lowPowerMode {
                intensityMultiplier *= 0.78
                eyeComfort = max(eyeComfort, 0.40)
                reasons.append("Low Power")
            }
        }

        // An accessibility setting of the system, so it applies even when Auto-Comfort is off.
        if environment.reduceMotion {
            motionScale = min(motionScale, 0.42)
            intensityMultiplier *= 0.65
            contrastSoftness = max(contrastSoftness, 0.30)
            allowLightning = false
            if autoComfortEnabled { reasons.append("Reduce Motion") }
        }

        return EffectiveComfortState(
            eyeComfort: max(0.0, min(1.0, eyeComfort)),
            contrastSoftness: max(0.0, min(1.0, contrastSoftness)),
            motionScale: max(0.25, min(1.0, motionScale)),
            intensityMultiplier: max(0.25, min(1.0, intensityMultiplier)),
            allowLightning: allowLightning,
            activeReasons: reasons
        )
    }

    private typealias BrightnessGetter = @convention(c) @Sendable (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32

    /// Apple silicon has no `IODisplayConnect` service, and macOS offers no public replacement.
    /// Looked up at run time, so a system without this framework simply reports no brightness.
    private static let displayServicesBrightness: BrightnessGetter? = {
        let path = "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices"
        guard let handle = dlopen(path, RTLD_LAZY), let symbol = dlsym(handle, "DisplayServicesGetBrightness") else { return nil }
        return unsafeBitCast(symbol, to: BrightnessGetter.self)
    }()

    private static func builtInDisplayID() -> CGDirectDisplayID? {
        var displays = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(displays.count), &displays, &count) == .success else { return nil }
        return displays.prefix(Int(count)).first { CGDisplayIsBuiltin($0) != 0 }
    }

    /// Returns nil when no display reports its brightness.
    static func currentDisplayBrightness() -> Double? {
        if let read = displayServicesBrightness {
            var level: Float = -1
            if read(builtInDisplayID() ?? CGMainDisplayID(), &level) == 0, (0...1).contains(level) {
                return Double(level)
            }
        }
        return legacyDisplayBrightness()
    }

    /// Public IOKit route, which works on Intel Macs.
    private static func legacyDisplayBrightness() -> Double? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IODisplayConnect"), &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        var service = IOIteratorNext(iterator)
        while service != 0 {
            let currentService = service
            defer { IOObjectRelease(currentService) }
            var level: Float = 0
            if IODisplayGetFloatParameter(currentService, 0, kIODisplayBrightnessKey as CFString, &level) == KERN_SUCCESS {
                return Double(max(0.0, min(1.0, level)))
            }
            service = IOIteratorNext(iterator)
        }
        return nil
    }

    @MainActor
    static func currentEnvironment(
        date: Date = Date(),
        includeDisplayBrightness: Bool = true
    ) -> ComfortEnvironment {
        let hour = Calendar.current.component(.hour, from: date)
        return ComfortEnvironment(
            hourOfDay: hour,
            displayBrightness: includeDisplayBrightness ? currentDisplayBrightness() : nil,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled
        )
    }
}

/// Fades the whole scene in and out so weather changes and the on/off switch never cut in a single frame.
struct WeatherTransition: Equatable, Sendable {
    static let enterSeconds: Float = 1.4
    static let switchSeconds: Float = 0.5
    static let stopSeconds: Float = 0.9

    /// 0 = nothing visible, 1 = full scene.
    private(set) var presence: Float = 0
    private(set) var isLeaving = false
    private var leaveSeconds: Float = WeatherTransition.stopSeconds

    var isRunning: Bool { isLeaving ? presence > 0 : presence < 1 }

    mutating func enter() {
        isLeaving = false
    }

    mutating func leave(over seconds: Float) {
        isLeaving = true
        leaveSeconds = max(seconds, 0.01)
    }

    mutating func restart() {
        presence = 0
        isLeaving = false
    }

    mutating func step(deltaTime: Float) {
        if isLeaving {
            presence = max(0, presence - deltaTime / leaveSeconds)
        } else {
            presence = min(1, presence + deltaTime / Self.enterSeconds)
        }
    }
}

/// Scene time for animation. Kept in double precision because the app runs for days: a 32-bit sum
/// loses whole frames after about a week and freezes every animation driven by it.
struct SceneClock: Sendable {
    /// Keeps the value handed to the shaders small enough for smooth 32-bit math.
    static let shaderPeriod: Double = 60 * 60

    private(set) var elapsed: Double = 0
    var shaderTime: Float { Float(elapsed.truncatingRemainder(dividingBy: Self.shaderPeriod)) }

    init(elapsed: Double = 0) {
        self.elapsed = elapsed
    }

    mutating func advance(by deltaTime: Float) {
        elapsed += Double(deltaTime)
    }
}

/// Picks the display frame rate. CPU cost scales with the number of frames submitted, so a display
/// with a still pointer and still windows drops to a lower rate and returns on the next movement.
struct FramePacer: Sendable {
    /// Long enough for avalanches and thrown powder (up to 2.8 s) to finish at the full rate.
    static let holdSeconds: TimeInterval = 3

    private var lastPointer: SIMD2<Float>?
    private var lastActivity: TimeInterval = -.infinity
    private(set) var isIdle = false

    mutating func noteActivity(now: TimeInterval) {
        lastActivity = now
        isIdle = false
    }

    mutating func update(now: TimeInterval, pointer: SIMD2<Float>?, sceneIsBusy: Bool) {
        if sceneIsBusy || pointer != lastPointer {
            noteActivity(now: now)
        }
        lastPointer = pointer
        isIdle = now - lastActivity >= Self.holdSeconds
    }

    /// Fast streaks need 30 FPS to read as motion; slow particles stay smooth at 20.
    /// Both divide 60 and 120 Hz evenly, which keeps frame spacing regular.
    func frameRate(target: Int, mode: WeatherMode) -> Int {
        guard isIdle else { return target }
        switch mode {
        case .blizzard, .rain, .storm: return min(target, 30)
        case .snow, .sakura, .autumn, .fireflies: return min(target, 20)
        }
    }
}

struct OverlayActivityInputs: Equatable, Sendable {
    var userActive: Bool
    var screenLocked: Bool = false
    var displayAsleep: Bool = false
    var sessionInactive: Bool = false
    var fullscreenAppCovering: Bool = false
    var overlayOccluded: Bool = false
}

enum OverlayActivityPolicy {
    /// Returns true only when the overlay is enabled by the user and actually visible on an awake, unlocked display.
    static func shouldRender(_ inputs: OverlayActivityInputs) -> Bool {
        inputs.userActive
            && !inputs.screenLocked
            && !inputs.displayAsleep
            && !inputs.sessionInactive
            && !inputs.fullscreenAppCovering
            && !inputs.overlayOccluded
    }

    /// Returns true when the app is allowed to keep event monitors or periodic background work alive.
    static func shouldRunBackgroundWork(_ inputs: OverlayActivityInputs) -> Bool {
        inputs.userActive
            && !inputs.screenLocked
            && !inputs.displayAsleep
            && !inputs.sessionInactive
    }

    /// Returns true when the display/session cannot reliably deliver another display-link frame,
    /// so the overlay should pause and order out immediately instead of waiting for a clear frame.
    static func shouldSuspendImmediately(_ inputs: OverlayActivityInputs) -> Bool {
        inputs.screenLocked || inputs.displayAsleep || inputs.sessionInactive
    }

    /// Returns true when an overlay that needs to be ordered out should pause and hide immediately
    /// rather than waiting for `onDidPauseAfterClear` on a future `draw(in:)` tick.
    static func shouldOrderOutImmediately(
        inputs: OverlayActivityInputs,
        orderOut: Bool,
        rendererAlreadyPaused: Bool,
        windowVisible: Bool
    ) -> Bool {
        guard orderOut && !shouldRender(inputs) else { return false }
        return shouldSuspendImmediately(inputs) || rendererAlreadyPaused || !windowVisible
    }

    /// Returns true when the lightweight fullscreen watcher should run because the regular obstacle
    /// timer is inactive while at least one display is rendering or suppressed by borderless fullscreen.
    static func shouldPollFullscreen(
        backgroundAllowed: Bool,
        hasObstacleTimer: Bool,
        renderingActive: Bool,
        hasFullscreenDisplays: Bool
    ) -> Bool {
        backgroundAllowed && !hasObstacleTimer && (renderingActive || hasFullscreenDisplays)
    }

    /// Keeps existing window obstacles in place while the scene is still fading out after the user
    /// turns weather off, so Reading Focus does not suddenly flash brighter and window caps sink smoothly.
    static func shouldClearObstaclesNow(
        backgroundAllowed: Bool,
        rendererIsDrawingScene: Bool
    ) -> Bool {
        !backgroundAllowed && !rendererIsDrawingScene
    }
}
