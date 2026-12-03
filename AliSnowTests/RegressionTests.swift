import Metal
import XCTest
@testable import AliSnow

final class RegressionTests: XCTestCase {
    @MainActor
    func testLegacySettingsSurviveSwitchAndFullReset() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("snow", forKey: "AliSnow.weatherMode")
        defaults.set(0.22, forKey: "AliSnow.intensity")
        let settings = AppSettings(defaults: defaults, syncLaunchAtLogin: false)
        settings.selectMode(.rain)
        settings.windStrength = -0.3
        let restored = AppSettings(defaults: defaults, syncLaunchAtLogin: false)
        restored.selectMode(.snow)
        XCTAssertEqual(restored.intensity, 0.22)
        restored.selectMode(.rain)
        XCTAssertEqual(restored.windStrength, -0.3)
        restored.resetCurrentPreset()
        XCTAssertEqual(restored.windStrength, WeatherMode.rain.defaultWind)
        restored.resetDefaults()
        XCTAssertEqual(restored.intensity, WeatherMode.snow.defaultIntensity)
    }

    func testReleaseOrdering() throws {
        XCTAssertEqual(try ReleaseChecker.availableVersion(current: "1.9.2", latest: "v1.10.0"), "v1.10.0")
        XCTAssertNil(try ReleaseChecker.availableVersion(current: "1.10.0", latest: "v1.9.2"))
        XCTAssertNil(try ReleaseChecker.availableVersion(current: "1.10.0", latest: "v1.10.0"))
        XCTAssertThrowsError(try ReleaseChecker.availableVersion(current: "1.0.0", latest: "v2..1"))
    }

    func testClipWindowSpanningTwoDisplays() {
        let display = CGRect(x: -800, y: 0, width: 800, height: 600)
        let window = CGRect(x: -80, y: 40, width: 260, height: 120)
        XCTAssertEqual(DesktopObstacleScanner.convertQuartzRectToMetalPixels(
            quartzRect: window, screenQuartzRect: display, scale: 2
        ), SIMD4<Float>(1440, 80, 160, 240))
    }

    func testSantaManualSummonDoesNotRestartActivePass() {
        var plow = SantaPlowState()
        plow.summon(viewportWidth: 1200, scale: 2, direction: -1)
        let start = plow
        plow.summon(viewportWidth: 1200, scale: 2, direction: 1)
        XCTAssertEqual(plow, start)
        XCTAssertLessThan(plow.bladeX(scale: 2), plow.centerX)
    }

    func testNightBoundariesAndMissingBrightness() {
        for (hour, night) in [(6, true), (7, false), (20, false), (21, true)] {
            let environment = ComfortEnvironment(hourOfDay: hour, displayBrightness: nil, reduceMotion: false, lowPowerMode: false)
            let comfort = ComfortPolicy.evaluate(comfortModeEnabled: false, userEyeComfort: 0,
                                                autoComfortEnabled: true, environment: environment)
            XCTAssertEqual(comfort.activeReasons.contains("Night"), night)
            XCTAssertFalse(comfort.activeReasons.contains("Low Brightness"))
        }
    }

    func testMovingWindowBudget() {
        let obstacles = (0..<64).map { index in
            TrackedObstacle(id: UInt64(index), rect: ObstacleRect(bounds: SIMD4<Float>(Float(index * 10), 100, 300, 180), kind: 0))
        }
        measure(metrics: [XCTClockMetric(), XCTCPUMetric(), XCTMemoryMetric()]) {
            var tracker = ObstacleInterpolator()
            tracker.updateTargets(obstacles)
            for _ in 0..<60 {
                _ = tracker.step(deltaTime: 1.0 / 60.0)
            }
        }
    }

    func testWindowCollisionFlagInCompiledKernel() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let library: MTLLibrary
        if let defaultLibrary = device.makeDefaultLibrary() {
            library = defaultLibrary
        } else if let url = Bundle.main.url(forResource: "SnowShaders", withExtension: "metal") {
            let source = try String(contentsOf: url, encoding: .utf8)
            library = try device.makeLibrary(source: source, options: nil)
        } else {
            XCTFail("Neither default.metallib nor SnowShaders.metal is available in the app bundle")
            return
        }
        let function = try XCTUnwrap(library.makeFunction(name: "updateWeather"))
        let pipeline = try device.makeComputePipelineState(function: function)
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let obstacle = ObstacleRect(bounds: SIMD4<Float>(0, 100, 800, 300), kind: 0)
        let particle = WeatherParticle(position: SIMD2<Float>(350, 99), velocity: SIMD2<Float>(0, 100),
                                       size: 3, depth: 1, phase: 0, alpha: 1, rotation: 0, spinSpeed: 0,
                                       colorVariant: 0, splashTimer: 0)
        for enabled: UInt32 in [0, 1] {
            var uniforms = WeatherUniforms(
                viewportSize: .init(800, 600), mousePosition: .zero, prevMousePosition: .zero, mouseVelocity: .zero,
                deltaTime: 1.0 / 60, time: 1, windStrength: 0, cursorRadius: 0, cursorEnabled: 0, backingScale: 1,
                lightningFlash: 0, accumulationEnabled: 1, eyeComfort: 0, readingFocusStrength: 1, motionScale: 1,
                contrastSoftness: 0, santaActive: 0, santaCenterX: 0, santaDirection: 1, windowTopsEnabled: enabled,
                debrisCount: 0, particleCount: 1, weatherMode: 0, obstacleCount: 1, heightmapBins: 1)
            let particles = try XCTUnwrap(device.makeBuffer(bytes: [particle], length: MemoryLayout<WeatherParticle>.stride, options: .storageModeShared))
            let cap = try XCTUnwrap(device.makeBuffer(length: 4, options: .storageModeShared))
            let floor = try XCTUnwrap(device.makeBuffer(length: 4, options: .storageModeShared))
            let smooth = try XCTUnwrap(device.makeBuffer(length: 4, options: .storageModeShared))
            let commands = try XCTUnwrap(queue.makeCommandBuffer())
            let encoder = try XCTUnwrap(commands.makeComputeCommandEncoder())
            var bounds = obstacle
            encoder.setComputePipelineState(pipeline)
            encoder.setBuffer(particles, offset: 0, index: 0)
            encoder.setBytes(&uniforms, length: MemoryLayout<WeatherUniforms>.stride, index: 1)
            encoder.setBytes(&bounds, length: MemoryLayout<ObstacleRect>.stride, index: 2)
            encoder.setBuffer(floor, offset: 0, index: 3)
            encoder.setBuffer(cap, offset: 0, index: 4)
            encoder.setBuffer(smooth, offset: 0, index: 5)
            let one = MTLSize(width: 1, height: 1, depth: 1)
            encoder.dispatchThreads(one, threadsPerThreadgroup: one)
            encoder.endEncoding()
            commands.commit()
            commands.waitUntilCompleted()
            XCTAssertNil(commands.error)
            XCTAssertEqual(cap.contents().load(as: UInt32.self) > 0, enabled == 1)
        }
    }

    func testRainSplashesAreForegroundSurfaceOnlyAndShortLived() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let library: MTLLibrary
        if let defaultLibrary = device.makeDefaultLibrary() {
            library = defaultLibrary
        } else if let url = Bundle.main.url(forResource: "SnowShaders", withExtension: "metal") {
            let source = try String(contentsOf: url, encoding: .utf8)
            library = try device.makeLibrary(source: source, options: nil)
        } else {
            XCTFail("Neither default.metallib nor SnowShaders.metal is available in the app bundle")
            return
        }

        let function = try XCTUnwrap(library.makeFunction(name: "updateWeather"))
        let pipeline = try device.makeComputePipelineState(function: function)
        let queue = try XCTUnwrap(device.makeCommandQueue())

        // 200 background drops (depth <= 0.72) + 200 foreground drops (depth > 0.72) hitting the screen bottom
        let halfCount = 200
        let totalCount = halfCount * 2
        var initial: [WeatherParticle] = []
        initial.reserveCapacity(totalCount)
        for i in 0..<totalCount {
            let isForeground = i >= halfCount
            let depth: Float = isForeground ? 0.88 : 0.45
            initial.append(WeatherParticle(
                position: SIMD2<Float>(Float(20 + (i % 100) * 7), 598),
                velocity: SIMD2<Float>(0, 700),
                size: 3,
                depth: depth,
                phase: Float(i) * 0.37,
                alpha: 0.7,
                rotation: 0,
                spinSpeed: 0,
                colorVariant: Float(i % 17) / 17.0,
                splashTimer: 0
            ))
        }

        var uniforms = WeatherUniforms(
            viewportSize: .init(800, 600), mousePosition: .init(400, 300), prevMousePosition: .init(400, 300),
            mouseVelocity: .zero, deltaTime: 1.0 / 60, time: 3.7, windStrength: 0.3, cursorRadius: 120,
            cursorEnabled: 1, backingScale: 1, lightningFlash: 0, accumulationEnabled: 1, eyeComfort: 0.35,
            readingFocusStrength: 1, motionScale: 1, contrastSoftness: 0.15, santaActive: 0, santaCenterX: 0,
            santaDirection: 1, windowTopsEnabled: 1, debrisCount: 0, particleCount: UInt32(totalCount),
            weatherMode: WeatherMode.rain.shaderIndex, obstacleCount: 0, heightmapBins: 16
        )

        let particlesBuf = try XCTUnwrap(device.makeBuffer(
            bytes: initial,
            length: MemoryLayout<WeatherParticle>.stride * totalCount,
            options: .storageModeShared
        ))
        let obstacleBuf = try XCTUnwrap(device.makeBuffer(length: MemoryLayout<ObstacleRect>.stride, options: .storageModeShared))
        let floorBuf = try XCTUnwrap(device.makeBuffer(length: 4 * 16, options: .storageModeShared))
        let capBuf = try XCTUnwrap(device.makeBuffer(length: 4, options: .storageModeShared))
        let smoothBuf = try XCTUnwrap(device.makeBuffer(length: 4 * 16, options: .storageModeShared))
        memset(floorBuf.contents(), 0, floorBuf.length)
        memset(smoothBuf.contents(), 0, smoothBuf.length)

        let commands = try XCTUnwrap(queue.makeCommandBuffer())
        let encoder = try XCTUnwrap(commands.makeComputeCommandEncoder())
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(particlesBuf, offset: 0, index: 0)
        encoder.setBytes(&uniforms, length: MemoryLayout<WeatherUniforms>.stride, index: 1)
        encoder.setBuffer(obstacleBuf, offset: 0, index: 2)
        encoder.setBuffer(floorBuf, offset: 0, index: 3)
        encoder.setBuffer(capBuf, offset: 0, index: 4)
        encoder.setBuffer(smoothBuf, offset: 0, index: 5)
        let tg = MTLSize(width: min(pipeline.maxTotalThreadsPerThreadgroup, 64), height: 1, depth: 1)
        encoder.dispatchThreads(MTLSize(width: totalCount, height: 1, depth: 1), threadsPerThreadgroup: tg)
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        XCTAssertNil(commands.error)

        let out = particlesBuf.contents().bindMemory(to: WeatherParticle.self, capacity: totalCount)
        var bgSplashes = 0
        var fgSplashes = 0
        for i in 0..<totalCount {
            if out[i].splashTimer > 0 {
                if i < halfCount {
                    bgSplashes += 1
                } else {
                    fgSplashes += 1
                    let lifetime = 1.0 / out[i].spinSpeed
                    XCTAssertGreaterThanOrEqual(lifetime, 0.19)
                    XCTAssertLessThanOrEqual(lifetime, 0.36)
                    XCTAssertEqual(out[i].velocity, .zero)
                }
            }
        }
        // Background drops never splash; foreground splashes occur rarely (around ~14% of impacts)
        XCTAssertEqual(bgSplashes, 0)
        XCTAssertGreaterThan(fgSplashes, 5)
        XCTAssertLessThan(fgSplashes, 65)
    }
}
