import XCTest
import simd
@testable import AliSnow

final class AliSnowLogicTests: XCTestCase {

    // MARK: - AppSettings Tests

    @MainActor
    func testAppSettingsDefaultsAndPersistence() {
        let suiteName = "com.alisnow.tests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(defaults: defaults, syncLaunchAtLogin: false)
        XCTAssertEqual(settings.weatherMode, .snow)
        XCTAssertTrue(settings.isActive)
        XCTAssertTrue(settings.comfortModeEnabled)
        XCTAssertEqual(settings.eyeComfort, 0.35, accuracy: 0.0001)
        XCTAssertTrue(settings.readingFocusEnabled)
        XCTAssertTrue(settings.autoComfortEnabled)

        settings.selectMode(.sakura)
        settings.eyeComfort = 0.7
        settings.readingFocusEnabled = false
        settings.targetFPS = 30

        let reloaded = AppSettings(defaults: defaults, syncLaunchAtLogin: false)
        XCTAssertEqual(reloaded.weatherMode, .sakura)
        XCTAssertEqual(reloaded.intensity, WeatherMode.sakura.defaultIntensity, accuracy: 0.0001)
        XCTAssertEqual(reloaded.eyeComfort, 0.7, accuracy: 0.0001)
        XCTAssertFalse(reloaded.readingFocusEnabled)
        XCTAssertEqual(reloaded.targetFPS, 30)

        reloaded.resetDefaults()
        XCTAssertEqual(reloaded.weatherMode, .snow)
        XCTAssertEqual(reloaded.eyeComfort, 0.35, accuracy: 0.0001)
        XCTAssertTrue(reloaded.readingFocusEnabled)
        XCTAssertEqual(reloaded.targetFPS, 60)
    }

    // MARK: - ComfortPolicy Tests

    func testComfortPolicyDaytimeNormal() {
        let env = ComfortEnvironment(
            hourOfDay: 14,
            displayBrightness: 0.8,
            reduceMotion: false,
            lowPowerMode: false
        )
        let state = ComfortPolicy.evaluate(
            comfortModeEnabled: true,
            userEyeComfort: 0.4,
            autoComfortEnabled: true,
            environment: env
        )

        XCTAssertEqual(state.eyeComfort, 0.4, accuracy: 0.001)
        XCTAssertEqual(state.intensityMultiplier, 1.0, accuracy: 0.001)
        XCTAssertTrue(state.allowLightning)
        XCTAssertTrue(state.activeReasons.isEmpty)
    }

    func testComfortPolicyNightReduceMotionAndLowPower() {
        let env = ComfortEnvironment(
            hourOfDay: 23,
            displayBrightness: 0.2,
            reduceMotion: true,
            lowPowerMode: true
        )
        let state = ComfortPolicy.evaluate(
            comfortModeEnabled: false,
            userEyeComfort: 0.0,
            autoComfortEnabled: true,
            environment: env
        )

        XCTAssertGreaterThanOrEqual(state.eyeComfort, 0.52)
        XCTAssertLessThanOrEqual(state.motionScale, 0.42)
        XCTAssertLessThan(state.intensityMultiplier, 0.6)
        XCTAssertFalse(state.allowLightning)
        XCTAssertTrue(state.activeReasons.contains("Night"))
        XCTAssertTrue(state.activeReasons.contains("Low Brightness"))
        XCTAssertTrue(state.activeReasons.contains("Reduce Motion"))
        XCTAssertTrue(state.activeReasons.contains("Low Power"))
    }

    // MARK: - HeightmapAccumulator Tests

    func testHeightmapDepositDiffusionAndBrush() {
        var map = HeightmapAccumulator(binCount: 64)
        map.deposit(normalizedX: 0.5, amount: 0.4)

        let center = Int(0.5 * 64)
        XCTAssertEqual(map.rawBins[center], 0.4, accuracy: 0.001)
        XCTAssertEqual(map.rawBins[center - 1], 0.208, accuracy: 0.001)
        XCTAssertEqual(map.rawBins[center + 1], 0.208, accuracy: 0.001)

        // Smoothing and diffusion bring smoothedBins up toward rawBins
        for _ in 0..<20 {
            map.step(deltaTime: 1.0 / 60.0)
        }
        XCTAssertGreaterThan(map.smoothedBins[center], 0.2)
        XCTAssertLessThanOrEqual(map.rawBins[center], 0.4)

        // Cursor brushing near 0.5 clears the snowdrift
        for _ in 0..<45 {
            map.step(
                deltaTime: 1.0 / 60.0,
                cursorNormalizedX: 0.5,
                cursorBrushRadiusNormalized: 0.12,
                cursorSpeedBoost: 2.0
            )
        }
        XCTAssertLessThan(map.rawBins[center], 0.05)
    }

    // MARK: - Obstacle Geometry & Interpolation Tests

    func testConvertQuartzRectToMetalPixelsScalingAndClipping() {
        let screenRect = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let windowRect = CGRect(x: 200, y: 100, width: 600, height: 400)

        let pixels1x = DesktopObstacleScanner.convertQuartzRectToMetalPixels(
            quartzRect: windowRect,
            screenQuartzRect: screenRect,
            scale: 1.0
        )
        XCTAssertEqual(pixels1x, SIMD4<Float>(200, 100, 600, 400))

        let pixels2x = DesktopObstacleScanner.convertQuartzRectToMetalPixels(
            quartzRect: windowRect,
            screenQuartzRect: screenRect,
            scale: 2.0
        )
        XCTAssertEqual(pixels2x, SIMD4<Float>(400, 200, 1200, 800))

        // Menu-bar edge item (y < 26) should be ignored
        let menuBarItem = CGRect(x: 100, y: 10, width: 300, height: 100)
        XCTAssertNil(
            DesktopObstacleScanner.convertQuartzRectToMetalPixels(
                quartzRect: menuBarItem,
                screenQuartzRect: screenRect,
                scale: 2.0
            )
        )
    }

    func testObstacleInterpolatorSmoothlyTracksAndEvicts() {
        var interpolator = ObstacleInterpolator(maxCount: 16)
        let startRect = ObstacleRect(bounds: SIMD4<Float>(100, 100, 400, 300), kind: 0, weight: 1.0)
        interpolator.updateTargets([TrackedObstacle(id: 42, rect: startRect)])

        // Initial fade-in
        var frame = interpolator.step(deltaTime: 1.0 / 60.0)
        XCTAssertEqual(frame.count, 1)
        XCTAssertLessThan(frame[0].weight, 0.5)

        // Move window smoothly to x=300
        let movedRect = ObstacleRect(bounds: SIMD4<Float>(300, 100, 400, 300), kind: 0, weight: 1.0)
        interpolator.updateTargets([TrackedObstacle(id: 42, rect: movedRect)])
        frame = interpolator.step(deltaTime: 1.0 / 60.0)
        XCTAssertGreaterThan(frame[0].bounds.x, 100)
        XCTAssertLessThan(frame[0].bounds.x, 300)

        // Converge after ~0.4s
        for _ in 0..<30 {
            frame = interpolator.step(deltaTime: 1.0 / 60.0)
        }
        XCTAssertEqual(frame[0].bounds.x, 300, accuracy: 2.0)
        XCTAssertGreaterThan(frame[0].weight, 0.9)

        // Close window -> emits disappeared event, fades out smoothly and gets evicted
        let closeEvents = interpolator.updateTargets([])
        XCTAssertEqual(closeEvents.count, 1)
        if case .disappeared(let id, _) = closeEvents[0] {
            XCTAssertEqual(id, 42)
        } else {
            XCTFail("Expected .disappeared event when closing tracked window")
        }
        for _ in 0..<60 {
            frame = interpolator.step(deltaTime: 1.0 / 60.0)
        }
        XCTAssertTrue(frame.isEmpty)
    }

    func testObstacleInterpolatorRapidMoveEmitsShakeEvent() {
        var interpolator = ObstacleInterpolator(maxCount: 8)
        let r1 = ObstacleRect(bounds: SIMD4<Float>(100, 100, 500, 300), kind: 0, weight: 1.0)
        _ = interpolator.updateTargets([TrackedObstacle(id: 7, rect: r1)])
        _ = interpolator.step(deltaTime: 1.0 / 60.0)

        let r2 = ObstacleRect(bounds: SIMD4<Float>(220, 100, 500, 300), kind: 0, weight: 1.0)
        let events = interpolator.updateTargets([TrackedObstacle(id: 7, rect: r2)], rapidMoveThresholdPx: 30)
        XCTAssertEqual(events.count, 1)
        if case .movedRapidly(let id, _, let hint) = events[0] {
            XCTAssertEqual(id, 7)
            XCTAssertEqual(hint.x, 120, accuracy: 0.1)
        } else {
            XCTFail("Expected .movedRapidly event on fast window drag")
        }
    }

    // MARK: - Santa Snowplow Tests

    func testSantaPlowAutoTriggerTraversalAndSprite() {
        var santa = SantaPlowState()
        santa.cooldownRemaining = 0

        // Below threshold -> stays idle
        let idle = santa.step(
            deltaTime: 1.0 / 60.0,
            viewportWidth: 2880,
            scale: 2.0,
            autoEnabled: true,
            peakDrift: 0.15,
            supportsAccumulation: true
        )
        XCTAssertFalse(idle.isActive)

        // Above threshold -> automatically dispatches
        let start = santa.step(
            deltaTime: 1.0 / 60.0,
            viewportWidth: 2880,
            scale: 2.0,
            autoEnabled: true,
            peakDrift: 0.55,
            supportsAccumulation: true
        )
        XCTAssertTrue(start.isActive)
        XCTAssertTrue(start.startedNewPass)

        // Advance until Santa crosses the entire screen
        var finished = false
        for _ in 0..<900 {
            let res = santa.step(
                deltaTime: 1.0 / 30.0,
                viewportWidth: 2880,
                scale: 2.0,
                autoEnabled: true,
                peakDrift: 0.10,
                supportsAccumulation: true
            )
            if res.finishedPass {
                finished = true
                break
            }
        }
        XCTAssertTrue(finished)
        XCTAssertFalse(santa.isActive)
        XCTAssertGreaterThan(santa.cooldownRemaining, 0)

        // Verify procedural sprite renders crisply
        let img = SantaPlowSprite.renderSpriteImage(width: 512, height: 256)
        XCTAssertNotNil(img)
        XCTAssertEqual(img?.width, 512)
        XCTAssertEqual(img?.height, 256)
    }

    // MARK: - Native Pixel Size Tests

    func testNativePixelSizeMatchesDPI() {
        let logical = CGSize(width: 1512, height: 982)
        XCTAssertEqual(SnowRenderer.nativePixelSize(boundsSize: logical, backingScale: 1.0), CGSize(width: 1512, height: 982))
        XCTAssertEqual(SnowRenderer.nativePixelSize(boundsSize: logical, backingScale: 2.0), CGSize(width: 3024, height: 1964))
    }
}
